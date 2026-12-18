#!/usr/bin/env bash
# Build the vmconnect-logon proxy module inside Ubuntu 26.10 (or a compatible
# distro) with freerdp-proxy + freerdp3-dev installed.
#
# Usage (from anywhere; repo root is derived from this script's location):
#   bash build/build-in-container.sh [--allow-missing-tests | --require-tests]
#
# Contract:
#   - Compiles all src/*.c into out/proxy-vmconnect-logon-plugin.so using the
#     distro FreeRDP 3 headers (no bundled FreeRDP source tree required).
#   - Generates out/manifest.env from the compiled FreeRDP headers:
#       BUILT_VERSION=<upstream FreeRDP version, e.g. 3.33.1>
#       ABI_SERIES=<major.minor, e.g. 3.33>
#       ALLOW_SAME_MINOR=1
#   - Compiles and runs tests/unit-state-test.c.
#   - Runs tests/smoke-load.sh and tests/installer-policy.sh (if the script
#     needs the packaged bundle it is staged first via build/package-bundle.sh).
#
# Test enforcement:
#   By default (CI mode) all three test files are REQUIRED; a missing file is a
#   hard error. For local prototyping only, pass --allow-missing-tests or set
#   ALLOW_MISSING_TESTS=1 to skip missing test files with a clear SKIP line.
#   CI never passes --allow-missing-tests.
#
# Test environment exported to the test scripts (they are run from repo root):
#   REPO_ROOT, OUT_DIR, PLUGIN_PATH, MANIFEST_PATH, BUNDLE_DIR, TARBALL_PATH

set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "${script_dir}/.." && pwd)
out_dir="${repo_root}/out"
plugin_path="${out_dir}/proxy-vmconnect-logon-plugin.so"
manifest_path="${out_dir}/manifest.env"
bundle_dir="${out_dir}/vmconnect-module"
tarball_path="${out_dir}/vmconnect-logon-module.tar.gz"

allow_missing_tests="${ALLOW_MISSING_TESTS:-0}"
while [ "$#" -gt 0 ]; do
	case "$1" in
		--allow-missing-tests)
			allow_missing_tests=1
			;;
		--require-tests)
			allow_missing_tests=0
			;;
		-h|--help)
			sed -n '2,28p' "$0"
			exit 0
			;;
		*)
			echo "ERROR: unknown argument: $1" >&2
			exit 2
			;;
	esac
	shift
done

die() {
	echo "ERROR: $*" >&2
	exit 1
}

mkdir -p "${out_dir}"

# ---------------------------------------------------------------------------
# Locate FreeRDP public headers (freerdp3-dev provides freerdp/server/proxy/).
# ---------------------------------------------------------------------------
freeerdp_cflags=()
if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists freerdp3 2>/dev/null; then
	# shellcheck disable=SC2207
	freeerdp_cflags=($(pkg-config --cflags freerdp3))
fi
for inc_dir in /usr/include/freerdp3 /usr/include/winpr3; do
	if [ -d "${inc_dir}" ]; then
		freeerdp_cflags+=("-isystem" "${inc_dir}")
	fi
done

proxy_api_header=""
for candidate in \
	/usr/include/freerdp3/freerdp/server/proxy/proxy_modules_api.h \
	/usr/include/freerdp/freerdp/server/proxy/proxy_modules_api.h; do
	if [ -f "${candidate}" ]; then
		proxy_api_header="${candidate}"
		break
	fi
done
if [ -z "${proxy_api_header}" ]; then
	die "proxy_modules_api.h not found; install freerdp3-dev (and freerdp-proxy)"
fi
echo "Using FreeRDP proxy module API header: ${proxy_api_header}"

# ---------------------------------------------------------------------------
# Determine upstream FreeRDP version + ABI series from compiled headers.
# ---------------------------------------------------------------------------
probe_dir=$(mktemp -d)
cleanup() { rm -rf "${probe_dir}"; }
trap cleanup EXIT

cat > "${probe_dir}/version-probe.c" <<'EOF'
#include <stdio.h>
#include <freerdp/version.h>

int main(void)
{
	printf("%d.%d.%d\n", FREERDP_VERSION_MAJOR, FREERDP_VERSION_MINOR,
	       FREERDP_VERSION_REVISION);
	return 0;
}
EOF
gcc -std=gnu11 "${freeerdp_cflags[@]}" -o "${probe_dir}/version-probe" \
	"${probe_dir}/version-probe.c"
built_version=$("${probe_dir}/version-probe")
case "${built_version}" in
	[0-9]*.[0-9]*.[0-9]*) ;;
	*) die "unexpected header version string: '${built_version}'" ;;
esac
IFS=. read -r ver_major ver_minor _ver_patch <<< "${built_version}"
abi_series="${ver_major}.${ver_minor}"

# Cross-check the runtime proxy version (must come from the same package set).
if command -v freerdp-proxy >/dev/null 2>&1; then
	proxy_version=$(freerdp-proxy --version 2>&1 |
		sed -n 's/.*FreeRDP version:[[:space:]]*//p' |
		head -n1 | tr -d '\r' | awk '{print $1}')
	if [ -n "${proxy_version}" ] && [ "${proxy_version}" != "${built_version}" ]; then
		die "FreeRDP header version ${built_version} != freerdp-proxy version ${proxy_version}"
	fi
else
	die "freerdp-proxy binary not found; install freerdp-proxy"
fi

# ---------------------------------------------------------------------------
# Compile all module sources.
# ---------------------------------------------------------------------------
shopt -s nullglob
src_files=("${repo_root}"/src/*.c)
shopt -u nullglob
if [ "${#src_files[@]}" -eq 0 ]; then
	die "no C sources found in ${repo_root}/src"
fi

echo "== Building module from src/*.c (${#src_files[@]} file(s)) =="
gcc -std=gnu11 -D_GNU_SOURCE -O2 -g -fPIC -shared -pthread \
	-Wall -Wextra -fvisibility=hidden \
	-I "${repo_root}/src" \
	"${freeerdp_cflags[@]}" \
	-o "${plugin_path}" \
	"${src_files[@]}" \
	-ldl

defined_symbols=$(nm -D --defined-only "${plugin_path}" | awk '{print $NF}')
if ! printf '%s\n' "${defined_symbols}" | grep -qx 'proxy_module_entry_point'; then
	die "compiled module does not export proxy_module_entry_point"
fi
unexpected_exports=$(printf '%s\n' "${defined_symbols}" |
	grep -vx 'proxy_module_entry_point' || true)
if [ -n "${unexpected_exports}" ]; then
	die "compiled module exports unexpected symbols: ${unexpected_exports}"
fi

# The module is header-only against FreeRDP/WinPR: it must not import
# FreeRDP/WinPR symbols at runtime (only libc/pthread are allowed).
if nm -D --undefined-only "${plugin_path}" | grep -E 'WLog|winpr|freerdp' >/dev/null; then
	echo "ERROR: unexpected WinPR/FreeRDP imports in ${plugin_path}" >&2
	nm -D --undefined-only "${plugin_path}" >&2
	exit 1
fi

needed_libs=$(readelf -d "${plugin_path}" |
	sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
for lib in ${needed_libs}; do
	case "${lib}" in
		libc.so.*|libpthread.so.*|libdl.so.*|ld-linux*.so.*) ;;
		*) die "unexpected NEEDED library in ${plugin_path}: ${lib}" ;;
	esac
done

file "${plugin_path}"
echo "--- defined dynamic symbols ---"
nm -D --defined-only "${plugin_path}"
echo "--- undefined dynamic symbols ---"
nm -D --undefined-only "${plugin_path}"
echo "--- NEEDED ---"
readelf -d "${plugin_path}" | grep NEEDED || true
sha256sum "${plugin_path}"

# ---------------------------------------------------------------------------
# Generate out/manifest.env from the compiled FreeRDP headers.
# ---------------------------------------------------------------------------
cat > "${manifest_path}" <<EOF
BUILT_VERSION=${built_version}
ABI_SERIES=${abi_series}
ALLOW_SAME_MINOR=1
EOF
echo "== Wrote ${manifest_path} =="
cat "${manifest_path}"

# ---------------------------------------------------------------------------
# Tests.
# ---------------------------------------------------------------------------
export REPO_ROOT="${repo_root}"
export OUT_DIR="${out_dir}"
export PLUGIN_PATH="${plugin_path}"
export MANIFEST_PATH="${manifest_path}"
export BUNDLE_DIR="${bundle_dir}"
export TARBALL_PATH="${tarball_path}"

# unit-state-test.c: compiled and run directly.
unit_test_src="${repo_root}/tests/unit-state-test.c"
if [ -f "${unit_test_src}" ]; then
	echo "== Running unit-state-test =="
	gcc -std=gnu11 -D_GNU_SOURCE -O2 -Wall -Wextra -Werror \
		-I "${repo_root}/src" \
		"${freeerdp_cflags[@]}" \
		-o "${probe_dir}/unit-state-test" \
		"${unit_test_src}"
	( cd "${repo_root}" && "${probe_dir}/unit-state-test" )
elif [ "${allow_missing_tests}" = "1" ]; then
	echo "== SKIP tests/unit-state-test.c (missing; allowed by --allow-missing-tests) =="
else
	die "required test file tests/unit-state-test.c is missing (CI mode; use --allow-missing-tests only for local prototyping)"
fi

# Runs a shell test from repo root; failing clearly when missing in CI mode.
run_shell_test() {
	local rel_path="$1"
	if [ -f "${repo_root}/${rel_path}" ]; then
		echo "== Running ${rel_path} =="
		( cd "${repo_root}" && bash "${rel_path}" )
	elif [ "${allow_missing_tests}" = "1" ]; then
		echo "== SKIP ${rel_path} (missing; allowed by --allow-missing-tests) =="
	else
		die "required test file ${rel_path} is missing (CI mode; use --allow-missing-tests only for local prototyping)"
	fi
}

# Stage the release bundle before the shell tests when its inputs exist so the
# tests can exercise the packaged layout if they want to (BUNDLE_DIR env).
if [ -f "${script_dir}/package-bundle.sh" ] && [ -f "${repo_root}/deploy/install.sh" ] && [ -f "${repo_root}/tests/smoke-load.sh" ]; then
	echo "== Staging bundle before shell tests =="
	bash "${script_dir}/package-bundle.sh"
fi

run_shell_test "tests/smoke-load.sh"
run_shell_test "tests/installer-policy.sh"

echo "== build-in-container: OK =="
