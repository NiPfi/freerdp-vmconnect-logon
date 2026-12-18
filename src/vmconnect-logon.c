// SPDX-License-Identifier: Apache-2.0
/**
 * FreeRDP proxy out-of-tree module: vmconnect-logon
 *
 * Synthesizes an RDP Save Session Info logon notification
 * (INFO_TYPE_LOGON_LONG) towards the front connection so that Hyper-V
 * VMConnect raises OnLoginComplete and makes its window resizable.
 *
 * Built against the public proxy module API of FreeRDP 3.33.1 only;
 * meant to be loaded by the stock freerdp-proxy via:
 *
 *   [Plugins]
 *   Modules=vmconnect-logon
 *
 * Behaviour:
 *  - At module entry, before touching the plugin manager, verify that the
 *    running libfreerdp3 has the same major/minor version as the headers
 *    this module was compiled against; refuse to register otherwise.
 *  - ClientPostConnect (target connection opened/activated): arm and
 *    re-arm the per-session notification state.
 *  - KeyboardEvent / UnicodeEvent / MouseEvent / MouseExEvent filters:
 *    on the first front input event after arming, attempt the notification
 *    once. On success it is marked sent; on failure the attempt flag is
 *    reset so the next input event retries (warnings rate-limited).
 *    Filters always return TRUE so input is proxied.
 *  - ClientPostDisconnect / ClientUninitConnect / ServerSessionEnd:
 *    release per-session state (idempotent, table entry removed first).
 *
 * All failures are logged and swallowed: the RDP session must never fail
 * because of this module.
 *
 * Logging goes directly to flushed stderr (no WinPR WLog); synchronization
 * uses pthread mutexes only, so the module imports no WinPR/FreeRDP
 * functions at runtime. The runtime version string is resolved lazily via
 * dlopen/dlsym.
 */

#include <dlfcn.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <freerdp/api.h>
#include <freerdp/freerdp.h>
#include <freerdp/session.h>
#include <freerdp/version.h>
#include <freerdp/server/proxy/proxy_modules_api.h>
#include <freerdp/server/proxy/proxy_context.h>

#include "vmconnect-state.h"
#include "vmconnect-version.h"

#define PLUGIN_NAME "vmconnect-logon"
#define FREERDP_LIBRARY_NAME "libfreerdp3.so.3"
#define FREERDP_VERSION_SYMBOL "freerdp_get_version_string"

static const char plugin_name[] = PLUGIN_NAME;
static const char plugin_desc[] =
    "Synthesizes an RDP Save Session Info logon notification for Hyper-V VMConnect";

typedef struct
{
	proxyPluginsManager* mgr;
	pthread_mutex_t lock;
	unsigned long long next_arm_id;
	int lock_initialized;
} vmconnect_plugin_ctx;

typedef const char* (*vm_freerdp_version_fn)(void);

static void vm_log(const char* fmt, ...)
{
	va_list ap;

	flockfile(stderr);
	fputs("[" PLUGIN_NAME "] ", stderr);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	fflush(stderr);
	funlockfile(stderr);
}

static int vm_symbol_to_version_fn(void* symbol, vm_freerdp_version_fn* fn)
{
	if (!symbol || !fn)
		return 0;

	union
	{
		void* object;
		vm_freerdp_version_fn function;
	} converted;

	converted.object = symbol;
	*fn = converted.function;
	return 1;
}

static int vm_copy_runtime_version(vm_freerdp_version_fn fn, char* out, size_t out_size)
{
	if (!fn || !out || (out_size == 0))
		return 0;

	const char* version = fn();
	if (!version)
		return 0;

	size_t len = strnlen(version, out_size);
	if (len == out_size)
	{
		out[0] = '\0';
		return 0;
	}

	memcpy(out, version, len + 1);
	return 1;
}

/*
 * Resolve the running FreeRDP version string dynamically:
 * 1. dlopen("libfreerdp3.so.3", RTLD_NOLOAD | RTLD_LAZY) + dlsym, then close.
 * 2. Fall back to dlsym(RTLD_DEFAULT, "freerdp_get_version_string").
 * Returns 1 and a NUL-terminated version in out, or 0 if unavailable.
 */
static int vm_lookup_runtime_version(char* out, size_t out_size)
{
	if (!out || (out_size == 0))
		return 0;
	out[0] = '\0';

	void* handle = dlopen(FREERDP_LIBRARY_NAME, RTLD_NOLOAD | RTLD_LAZY);
	if (handle)
	{
		vm_freerdp_version_fn fn = NULL;
		int ok = 0;
		if (vm_symbol_to_version_fn(dlsym(handle, FREERDP_VERSION_SYMBOL), &fn))
			ok = vm_copy_runtime_version(fn, out, out_size);
		dlclose(handle);
		if (ok)
			return 1;
		out[0] = '\0';
	}

	vm_freerdp_version_fn fn = NULL;
	if (!vm_symbol_to_version_fn(dlsym(RTLD_DEFAULT, FREERDP_VERSION_SYMBOL), &fn))
		return 0;
	return vm_copy_runtime_version(fn, out, out_size);
}

static const char* vm_session_id(proxyData* pdata)
{
	if (!pdata || (pdata->session_id[0] == '\0'))
		return "(none)";
	return pdata->session_id;
}

static vmconnect_plugin_ctx* vm_ctx_from_plugin(proxyPlugin* plugin)
{
	if (!plugin || !plugin->custom || !plugin->mgr)
		return NULL;

	vmconnect_plugin_ctx* ctx = (vmconnect_plugin_ctx*)plugin->custom;
	if (!ctx->lock_initialized || !ctx->mgr || !ctx->mgr->GetPluginData ||
	    !ctx->mgr->SetPluginData)
		return NULL;
	return ctx;
}

/* Caller must hold ctx->lock. */
static vmconnect_state* vm_get_state_locked(vmconnect_plugin_ctx* ctx, proxyData* pdata)
{
	return (vmconnect_state*)ctx->mgr->GetPluginData(ctx->mgr, plugin_name, pdata);
}

static void vm_clear_state(proxyPlugin* plugin, proxyData* pdata, const char* hook)
{
	vmconnect_plugin_ctx* ctx = vm_ctx_from_plugin(plugin);
	if (!ctx || !pdata)
		return;

	int cleared = 0;
	pthread_mutex_lock(&ctx->lock);
	vmconnect_state* state = vm_get_state_locked(ctx, pdata);
	if (state)
	{
		/* Removes the table entry; SetPluginData returns FALSE when data == NULL. */
		(void)ctx->mgr->SetPluginData(ctx->mgr, plugin_name, pdata, NULL);
		free(state);
		cleared = 1;
	}
	pthread_mutex_unlock(&ctx->lock);

	if (cleared)
		vm_log("session state cleared (hook=%s, session=%s)", hook, vm_session_id(pdata));
}

static BOOL vm_plugin_unload(proxyPlugin* plugin)
{
	if (plugin)
	{
		vmconnect_plugin_ctx* ctx = (vmconnect_plugin_ctx*)plugin->custom;
		if (ctx)
		{
			if (ctx->lock_initialized)
			{
				pthread_mutex_destroy(&ctx->lock);
				ctx->lock_initialized = 0;
			}
			free(ctx);
			plugin->custom = NULL;
		}
	}
	vm_log("unloaded");
	return TRUE;
}

static BOOL vm_client_uninit_connect(proxyPlugin* plugin, proxyData* pdata, void* custom)
{
	(void)custom;
	vm_clear_state(plugin, pdata, "ClientUninitConnect");
	return TRUE;
}

static BOOL vm_client_post_disconnect(proxyPlugin* plugin, proxyData* pdata, void* custom)
{
	(void)custom;
	vm_clear_state(plugin, pdata, "ClientPostDisconnect");
	return TRUE;
}

static BOOL vm_server_session_end(proxyPlugin* plugin, proxyData* pdata, void* custom)
{
	(void)custom;
	vm_clear_state(plugin, pdata, "ServerSessionEnd");
	return TRUE;
}

static BOOL vm_client_post_connect(proxyPlugin* plugin, proxyData* pdata, void* custom)
{
	(void)custom;

	vmconnect_plugin_ctx* ctx = vm_ctx_from_plugin(plugin);
	if (!ctx || !pdata)
		return TRUE;

	int armed = 0;
	int alloc_failed = 0;
	int set_failed = 0;

	pthread_mutex_lock(&ctx->lock);
	vmconnect_state* state = vm_get_state_locked(ctx, pdata);
	if (!state)
	{
		state = (vmconnect_state*)calloc(1, sizeof(*state));
		if (state)
		{
			if (!ctx->mgr->SetPluginData(ctx->mgr, plugin_name, pdata, state))
			{
				set_failed = 1;
				free(state);
				state = NULL;
			}
		}
		else
			alloc_failed = 1;
	}
	if (state)
	{
		vmconnect_state_arm(state, ++ctx->next_arm_id);
		armed = 1;
	}
	pthread_mutex_unlock(&ctx->lock);

	if (alloc_failed)
		vm_log("could not allocate session state; logon notification disabled (session=%s)",
		       vm_session_id(pdata));
	else if (set_failed)
		vm_log("SetPluginData failed; logon notification disabled (session=%s)",
		       vm_session_id(pdata));
	else if (armed)
		vm_log("target connected; logon notification armed (session=%s)", vm_session_id(pdata));

	return TRUE;
}

/* Attempt the synthetic logon notification if armed. Never fails the session. */
static void vm_maybe_send_logon(proxyPlugin* plugin, proxyData* pdata)
{
	vmconnect_plugin_ctx* ctx = vm_ctx_from_plugin(plugin);
	if (!ctx || !pdata)
		return;

	int attempt = 0;
	unsigned long long arm_id = 0;

	pthread_mutex_lock(&ctx->lock);
	vmconnect_state* state = vm_get_state_locked(ctx, pdata);
	if (vmconnect_state_take_attempt(state, &arm_id))
		attempt = 1;
	pthread_mutex_unlock(&ctx->lock);

	if (!attempt)
		return;

	rdpContext* front = pdata->ps;
	int ok = 0;
	const char* reason = NULL;

	if (!front)
		reason = "front context unavailable";
	else if (!front->update)
		reason = "front update unavailable";
	else if (!front->update->SaveSessionInfo)
		reason = "SaveSessionInfo callback unavailable";
	else
	{
		logon_info info = { 0 };
		info.sessionId = 0;
		info.username = "vmconnect";
		info.domain = "";

		ok = front->update->SaveSessionInfo(front, INFO_TYPE_LOGON_LONG, &info) ? 1 : 0;
		if (!ok)
			reason = "SaveSessionInfo returned FALSE";
	}

	int matched = 0;
	int warn = 0;
	unsigned long failures = 0;

	pthread_mutex_lock(&ctx->lock);
	state = vm_get_state_locked(ctx, pdata);
	if (vmconnect_state_finish(state, arm_id, ok))
	{
		matched = 1;
		if (!ok)
		{
			failures = state->failures;
			warn = vmconnect_failure_should_log(failures);
		}
	}
	pthread_mutex_unlock(&ctx->lock);

	if (ok)
		vm_log("synthetic SaveSessionInfo sent (type=LOGON_LONG, session=%s)",
		       vm_session_id(pdata));
	else if (!matched)
		vm_log("SaveSessionInfo failed (%s); session state changed or ended, not retrying",
		       reason ? reason : "unknown error");
	else if (warn)
		vm_log("SaveSessionInfo failed #%lu (%s); will retry on next input", failures,
		       reason ? reason : "unknown error");
}

/* Input filters: always proxy the event. */
static BOOL vm_filter_keyboard_event(proxyPlugin* plugin, proxyData* pdata, void* param)
{
	(void)param;
	vm_maybe_send_logon(plugin, pdata);
	return TRUE;
}

static BOOL vm_filter_unicode_event(proxyPlugin* plugin, proxyData* pdata, void* param)
{
	(void)param;
	vm_maybe_send_logon(plugin, pdata);
	return TRUE;
}

static BOOL vm_filter_mouse_event(proxyPlugin* plugin, proxyData* pdata, void* param)
{
	(void)param;
	vm_maybe_send_logon(plugin, pdata);
	return TRUE;
}

static BOOL vm_filter_mouse_ex_event(proxyPlugin* plugin, proxyData* pdata, void* param)
{
	(void)param;
	vm_maybe_send_logon(plugin, pdata);
	return TRUE;
}

#ifdef __cplusplus
extern "C"
{
#endif

	FREERDP_API BOOL proxy_module_entry_point(proxyPluginsManager* plugins_manager, void* userdata);

	BOOL proxy_module_entry_point(proxyPluginsManager* plugins_manager, void* userdata)
	{
		/* Runtime ABI gate: runs before touching plugins_manager or any proxy struct. */
		char running_buf[64];
		const char* running = NULL;
		if (vm_lookup_runtime_version(running_buf, sizeof(running_buf)))
			running = running_buf;

		const vmconnect_version_result version_status =
		    vmconnect_version_check(running, FREERDP_VERSION_MAJOR, FREERDP_VERSION_MINOR);

		if (version_status == VMCONNECT_VERSION_UNAVAILABLE)
		{
			vm_log("refusing to register: built for FreeRDP %d.%d.x, running version unavailable",
			       FREERDP_VERSION_MAJOR, FREERDP_VERSION_MINOR);
			return FALSE;
		}
		if (version_status == VMCONNECT_VERSION_MALFORMED)
		{
			vm_log("refusing to register: built for FreeRDP %d.%d.x, running version malformed (\"%s\")",
			       FREERDP_VERSION_MAJOR, FREERDP_VERSION_MINOR, running ? running : "");
			return FALSE;
		}
		if (version_status != VMCONNECT_VERSION_COMPATIBLE)
		{
			vm_log("refusing to register: built for FreeRDP %d.%d.x, running %s",
			       FREERDP_VERSION_MAJOR, FREERDP_VERSION_MINOR, running ? running : "unknown");
			return FALSE;
		}

		if (!plugins_manager || !plugins_manager->RegisterPlugin)
		{
			vm_log("invalid plugin manager");
			return FALSE;
		}

		vmconnect_plugin_ctx* ctx = (vmconnect_plugin_ctx*)calloc(1, sizeof(*ctx));
		if (!ctx)
		{
			vm_log("out of memory");
			return FALSE;
		}

		ctx->mgr = plugins_manager;
		if (pthread_mutex_init(&ctx->lock, NULL) != 0)
		{
			vm_log("pthread_mutex_init failed");
			free(ctx);
			return FALSE;
		}
		ctx->lock_initialized = 1;

		proxyPlugin plugin = { 0 };
		plugin.name = plugin_name;
		plugin.description = plugin_desc;
		plugin.userdata = userdata;
		plugin.custom = ctx;
		plugin.PluginUnload = vm_plugin_unload;
		plugin.ClientPostConnect = vm_client_post_connect;
		plugin.ClientPostDisconnect = vm_client_post_disconnect;
		plugin.ClientUninitConnect = vm_client_uninit_connect;
		plugin.ServerSessionEnd = vm_server_session_end;
		plugin.KeyboardEvent = vm_filter_keyboard_event;
		plugin.UnicodeEvent = vm_filter_unicode_event;
		plugin.MouseEvent = vm_filter_mouse_event;
		plugin.MouseExEvent = vm_filter_mouse_ex_event;

		if (!plugins_manager->RegisterPlugin(plugins_manager, &plugin))
		{
			vm_log("RegisterPlugin failed");
			pthread_mutex_destroy(&ctx->lock);
			ctx->lock_initialized = 0;
			free(ctx);
			return FALSE;
		}

		vm_log("registered (built for FreeRDP %d.%d.%d proxy module API, running %s)",
		       FREERDP_VERSION_MAJOR, FREERDP_VERSION_MINOR, FREERDP_VERSION_REVISION,
		       running ? running : "unknown");
		return TRUE;
	}

#ifdef __cplusplus
}
#endif
