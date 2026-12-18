# Architecture

## Problem

Hyper-V VMConnect uses an RDP ActiveX control for Enhanced Session mode. The control enables window resizing only after it raises `OnLoginComplete`. A Windows RDP server raises that callback by sending a Save Session Info PDU that contains a logon notification: `INFOTYPE_LOGON`, `INFOTYPE_LOGON_LONG`, or `INFOTYPE_LOGON_PLAINNOTIFY`.

GNOME Remote Desktop (GRD) sends no logon notification. VMConnect therefore keeps a fixed-size window, even though GRD supports MS-RDPEDISP and DisplayControl resizing.

## Approach

The `vmconnect-logon` module is an out-of-tree FreeRDP proxy module loaded by the stock `/usr/bin/freerdp-proxy` through the optional plugin list in `proxy.ini`:

```ini
[Plugins]
Modules=vmconnect-logon
```

The module uses the public proxy module API of FreeRDP 3.33.1. It does not patch or shadow FreeRDP libraries, and it does not wrap the proxy binary. The only file installed outside the bundle is `proxy-vmconnect-logon-plugin.so` in `/usr/lib/x86_64-linux-gnu/freerdp3/proxy/`.

## Sequence

```text
VMConnect (front)          freerdp-proxy + vmconnect-logon          GRD (target)
     |                                  |                                |
     | Enhanced Session connect         |                                |
     |--------------------------------->| proxy connects to GRD          |
     |                                  |------------------------------->|
     |                                  | ClientPostConnect: arm session |
     |  first mouse or keyboard input    |                                |
     |--------------------------------->| input is proxied unchanged     |
     |                                  | SaveSessionInfo(INFO_TYPE_LOGON_LONG)
     |<---------------------------------|                                |
     | OnLoginComplete: window resizable |                                |
     | user resizes the window          | MS-RDPEDISP/DisplayControl     |
     |--------------------------------->|------------------------------->|
     |                                  | Mutter virtual monitor resized |
```

The notification is sent on the front input/server path through the front `rdpContext`. GRD still owns the display session and performs the resize through its existing DisplayControl channel.

## Hooks and timing

| Hook | Action |
| --- | --- |
| `ClientPostConnect` | Allocates and arms per-session state when the target connection is established. Re-arms on reconnect or server redirection. |
| `KeyboardEvent`, `UnicodeEvent`, `MouseEvent`, `MouseExEvent` | On the first front input after arming, attempts the Save Session Info notification once. The filter always returns `TRUE`, so input is never dropped or changed. |
| `ClientPostDisconnect`, `ClientUninitConnect`, `ServerSessionEnd` | Removes the session state. The table entry is removed before the state is freed, and repeated calls are safe. |

The first input after the target connection is required because the module sends the notification from the front input path. After a successful send the session is marked done. If the send fails, the attempt flag is reset and a later input retries; repeated warnings are rate-limited.

The module keeps one state entry per proxy session under a mutex. It removes the entry on disconnect and session end, so separate front connections do not inherit each other's state. Logging goes directly to flushed stderr with the prefix `[vmconnect-logon]`. At runtime the module imports only libc and pthread functions, not WinPR or FreeRDP.

## Version gate

At load time the module compares the running FreeRDP version from `freerdp_get_version_string()` (major.minor) with the version in the headers it was compiled against. If they differ, registration is refused before any proxy structure is touched.

Module loading is optional in the stock proxy. When the gate refuses the module, or when the load fails for another reason, the proxy continues to run without it and Enhanced Session still connects at a fixed window size.

## Failure and fallback chain

Provisioning installs the bundle and adds the `[Plugins]` section to `proxy.ini` only when the installer succeeds and its version policy passes. If installation fails or the installed FreeRDP version is not accepted, provisioning leaves the stock proxy without the plugin section, so Enhanced Session continues to work at a fixed size.

After an unattended FreeRDP upgrade, the installer is not in the path. The runtime version gate covers that case by refusing registration on a major.minor mismatch.

The client updater treats a lack of compatible builds as a safe no-op and never edits `proxy.ini`. A legacy patched-proxy setup exists outside this repository as a fallback; it is not the shipped path.

## Security notes

The synthetic Save Session Info logon notification carries UI state only. It tells the client that a logon completed, which is what VMConnect uses to enable resizing. It does not authenticate anything, skip credentials, or change the RDP security handshake.

The module reacts only after the target connection is established and only once per armed session. It forwards all input unchanged and swallows its own failures so an RDP session cannot fail because of the module. Log lines contain hook names, session identifiers, and attempt results, but no credentials.

## Verified scope

The module was verified on Ubuntu 26.10 with GNOME 51, GRD 51, and FreeRDP 3.33.1. After the first input, resizing VMConnect changed the Mutter virtual monitor to `2204x1113`. Resize on the GDM greeter and long reconnect cycles are not yet covered by the verified test.
