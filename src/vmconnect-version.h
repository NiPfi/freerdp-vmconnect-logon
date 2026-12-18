// SPDX-License-Identifier: Apache-2.0
#ifndef VMCONNECT_VERSION_H
#define VMCONNECT_VERSION_H

/*
 * Pure FreeRDP runtime/compile-time version gate helpers.
 * No WinPR/FreeRDP/pthread/dlopen dependencies: production code passes the
 * compile-time major/minor and the dynamically resolved version string.
 */

typedef struct
{
	int major;
	int minor;
	int patch;
} vmconnect_version;

typedef enum
{
	VMCONNECT_VERSION_COMPATIBLE = 0,
	VMCONNECT_VERSION_UNAVAILABLE,
	VMCONNECT_VERSION_MALFORMED,
	VMCONNECT_VERSION_INCOMPATIBLE
} vmconnect_version_result;

/* Strictly parse "X.Y.Z" (ASCII digits only, no suffix or whitespace). */
static inline int vmconnect_version_parse(const char* text, vmconnect_version* out)
{
	if (!text || !out || text[0] == '\0')
		return 0;

	int parts[3] = { 0, 0, 0 };
	const char* p = text;

	for (int i = 0; i < 3; i++)
	{
		if ((*p < '0') || (*p > '9'))
			return 0;

		int value = 0;
		int digits = 0;
		while ((*p >= '0') && (*p <= '9'))
		{
			if (++digits > 9)
				return 0;
			value = (value * 10) + (*p - '0');
			p++;
		}
		parts[i] = value;

		if (i < 2)
		{
			if (*p != '.')
				return 0;
			p++;
		}
	}

	if (*p != '\0')
		return 0;

	out->major = parts[0];
	out->minor = parts[1];
	out->patch = parts[2];
	return 1;
}

/*
 * Decide whether a running version string is compatible with the built
 * FreeRDP major/minor. Patch level is not compared.
 */
static inline vmconnect_version_result
vmconnect_version_check(const char* running, int built_major, int built_minor)
{
	if (!running || running[0] == '\0')
		return VMCONNECT_VERSION_UNAVAILABLE;

	vmconnect_version parsed = { 0, 0, 0 };
	if (!vmconnect_version_parse(running, &parsed))
		return VMCONNECT_VERSION_MALFORMED;

	if ((parsed.major != built_major) || (parsed.minor != built_minor))
		return VMCONNECT_VERSION_INCOMPATIBLE;

	return VMCONNECT_VERSION_COMPATIBLE;
}

#endif /* VMCONNECT_VERSION_H */
