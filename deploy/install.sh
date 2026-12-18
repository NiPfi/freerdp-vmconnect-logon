#!/usr/bin/env bash
# Install the out-of-tree vmconnect-logon module for the stock freerdp-proxy.
#
# Expected layout: this script sits in the bundle root together with
#   proxy-vmconnect-logon-plugin.so
#   manifest.env
#   SHA256SUMS
#
# Usage:
#   sudo bash install.sh                    # install the plugin only
#   sudo bash install.sh --restart-hv-proxy # install and restart hv-proxy.service
#   bash install.sh --check-only            # verify only, no root/writes needed
#
# Test hooks (container/CI only; do not use on a real host):
#   VMCONNECT_PROXY_BIN   override freerdp-proxy binary (default /usr/bin/freerdp-proxy)
#   VMCONNECT_PLUGIN_DIR  override plugin directory (default /usr/lib/x86_64-linux-gnu/freerdp3/proxy)
#
# The module is optional at the proxy level: if it later fails to load, the
# stock proxy still starts (VMConnect just keeps its fixed-size window).
set -euo pipefail

SRC_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROXY_BIN="${VMCONNECT_PROXY_BIN:-/usr/bin/freerdp-proxy}"
PLUGIN_DIR="${VMCONNECT_PLUGIN_DIR:-/usr/lib/x86_64-linux-gnu/freerdp3/proxy}"
MODULE_NAME="vmconnect-logon"
MODULE_SO="proxy-${MODULE_NAME}-plugin.so"
MANIFEST="manifest.env"
CHECKSUMS="SHA256SUMS"
TMP=""

CHECK_ONLY=0
RESTART_HV_PROXY=0

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'EOF'
Usage: install.sh [--check-only] [--restart-hv-proxy]

  --check-only         Verify checksums, manifest and proxy version, then exit.
  --restart-hv-proxy   After installing, daemon-reload and restart hv-proxy.service.
  -h, --help           Show this help.
EOF
}

for arg in "$@"; do
    case "$arg" in
        --check-only) CHECK_ONLY=1 ;;
        --restart-hv-proxy) RESTART_HV_PROXY=1 ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'ERROR: unknown option: %s\n' "$arg" >&2; usage >&2; exit 2 ;;
    esac
done

cleanup() {
    if [ -n "${TMP:-}" ]; then rm -f -- "$TMP" 2>/dev/null || true; fi
}
trap cleanup EXIT

if [ "$CHECK_ONLY" -ne 1 ] && [ "$(id -u)" -ne 0 ]; then
    die "run as root (sudo bash $0), or use --check-only for read-only checks"
fi

for f in "$MODULE_SO" "$MANIFEST" "$CHECKSUMS"; do
    [ -f "$SRC_DIR/$f" ] || die "missing bundle file: $SRC_DIR/$f"
done
[ -s "$SRC_DIR/$MODULE_SO" ] || die "plugin file is empty: $SRC_DIR/$MODULE_SO"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum not found"

# Verify bundle integrity before trusting manifest.env or installing anything.
( cd "$SRC_DIR" && sha256sum -c "$CHECKSUMS" ) || die "checksum verification failed for $SRC_DIR/$CHECKSUMS"

# --- Parse manifest.env safely (never source it) ---
BUILT_VERSION=""
ABI_SERIES=""
ALLOW_SAME_MINOR=0
seen_built=0
seen_abi=0
seen_allow=0
line_no=0

while IFS= read -r line || [ -n "$line" ]; do
    line_no=$((line_no + 1))
    if [[ "$line" == *$'\r'* ]]; then
        die "$MANIFEST:$line_no: CR characters are not allowed"
    fi
    [ -n "$line" ] || continue
    [[ "$line" == \#* ]] && continue
    if [[ "$line" != *=* ]]; then
        die "$MANIFEST:$line_no: malformed line (expected KEY=VALUE)"
    fi
    if [[ "$line" =~ [[:space:]] ]]; then
        die "$MANIFEST:$line_no: whitespace is not allowed"
    fi

    key="${line%%=*}"
    val="${line#*=}"
    if [[ ! "$key" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
        die "$MANIFEST:$line_no: malformed key: $key"
    fi

    case "$key" in
        BUILT_VERSION)
            [ "$seen_built" -eq 0 ] || die "$MANIFEST:$line_no: duplicate key: $key"
            seen_built=1
            BUILT_VERSION="$val"
            ;;
        ABI_SERIES)
            [ "$seen_abi" -eq 0 ] || die "$MANIFEST:$line_no: duplicate key: $key"
            seen_abi=1
            ABI_SERIES="$val"
            ;;
        ALLOW_SAME_MINOR)
            [ "$seen_allow" -eq 0 ] || die "$MANIFEST:$line_no: duplicate key: $key"
            seen_allow=1
            ALLOW_SAME_MINOR="$val"
            ;;
        *)
            die "$MANIFEST:$line_no: unknown key: $key"
            ;;
    esac
done < "$SRC_DIR/$MANIFEST"

[ "$seen_built" -eq 1 ] || die "$MANIFEST: missing required key BUILT_VERSION"
[ "$seen_abi" -eq 1 ] || die "$MANIFEST: missing required key ABI_SERIES"

if [[ ! "$BUILT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    die "$MANIFEST: BUILT_VERSION must be x.y.z, got '$BUILT_VERSION'"
fi
if [[ ! "$ABI_SERIES" =~ ^[0-9]+\.[0-9]+$ ]]; then
    die "$MANIFEST: ABI_SERIES must be x.y, got '$ABI_SERIES'"
fi
case "$ALLOW_SAME_MINOR" in
    0|1) ;;
    *) die "$MANIFEST: ALLOW_SAME_MINOR must be 0 or 1, got '$ALLOW_SAME_MINOR'" ;;
esac
if [ "${BUILT_VERSION%.*}" != "$ABI_SERIES" ]; then
    die "$MANIFEST: BUILT_VERSION $BUILT_VERSION major.minor does not match ABI_SERIES $ABI_SERIES"
fi

# --- Check the installed stock proxy version ---
[ -x "$PROXY_BIN" ] || die "stock proxy not found or not executable: $PROXY_BIN"

VERSION_OUTPUT="$("$PROXY_BIN" --version 2>&1 || true)"
VERSION_OUTPUT="${VERSION_OUTPUT//$'\r'/}"
ACTUAL_VERSION=""
if [[ "$VERSION_OUTPUT" =~ FreeRDP\ version:[[:space:]]*([^[:space:]]+) ]]; then
    ACTUAL_VERSION="${BASH_REMATCH[1]}"
fi
if [[ ! "$ACTUAL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    die "could not determine FreeRDP x.y.z version from '$PROXY_BIN --version' (reported: '${ACTUAL_VERSION:-none}')"
fi

COMPAT=""
REBUILD_NOTE=""
if [ "$ACTUAL_VERSION" = "$BUILT_VERSION" ]; then
    COMPAT="exact"
elif [ "${ACTUAL_VERSION%.*}" = "$ABI_SERIES" ]; then
    if [ "$ALLOW_SAME_MINOR" = "1" ]; then
        COMPAT="same-minor"
        REBUILD_NOTE="rebuild recommended: proxy $ACTUAL_VERSION vs built $BUILT_VERSION"
        printf 'WARNING: proxy reports FreeRDP %s, module was built for %s (same ABI series %s); allowed by ALLOW_SAME_MINOR=1; rebuild recommended.\n' \
            "$ACTUAL_VERSION" "$BUILT_VERSION" "$ABI_SERIES"
    else
        die "FreeRDP version mismatch: module built for $BUILT_VERSION (ABI series $ABI_SERIES), proxy reports $ACTUAL_VERSION; same ABI series but ALLOW_SAME_MINOR=0; rebuild required; not installing"
    fi
else
    die "FreeRDP version incompatible: module built for $BUILT_VERSION (ABI series $ABI_SERIES), proxy reports $ACTUAL_VERSION; different ABI series; rebuild required; not installing"
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ -d "$PLUGIN_DIR" ]; then
        printf 'check-only: compatible (%s); would install %s -> %s (mode 0755)\n' \
            "$COMPAT" "$SRC_DIR/$MODULE_SO" "$PLUGIN_DIR/$MODULE_SO"
    else
        printf 'check-only: compatible (%s); would create %s and install %s (mode 0755)\n' \
            "$COMPAT" "$PLUGIN_DIR" "$PLUGIN_DIR/$MODULE_SO"
    fi
    if [ "$RESTART_HV_PROXY" -eq 1 ]; then
        printf 'check-only: would restart hv-proxy.service\n'
    fi
    printf 'check-only: OK (no changes made)\n'
    exit 0
fi

install -d -m 0755 "$PLUGIN_DIR" || die "cannot create plugin directory: $PLUGIN_DIR"
TMP="${PLUGIN_DIR}/.${MODULE_SO}.tmp.$$"
install -m 0755 "$SRC_DIR/$MODULE_SO" "$TMP" || die "failed to stage plugin in $PLUGIN_DIR"
mv -f -- "$TMP" "$PLUGIN_DIR/$MODULE_SO" || die "failed to install plugin at $PLUGIN_DIR/$MODULE_SO"
TMP=""

if [ -n "$REBUILD_NOTE" ]; then
    printf 'Installed %s for FreeRDP %s at %s (%s)\n' \
        "$MODULE_NAME" "$ACTUAL_VERSION" "$PLUGIN_DIR/$MODULE_SO" "$REBUILD_NOTE"
else
    printf 'Installed %s for FreeRDP %s at %s\n' \
        "$MODULE_NAME" "$ACTUAL_VERSION" "$PLUGIN_DIR/$MODULE_SO"
fi

if [ "$RESTART_HV_PROXY" -eq 1 ]; then
    command -v systemctl >/dev/null 2>&1 || die "systemctl not found (required for --restart-hv-proxy)"
    systemctl daemon-reload || die "systemctl daemon-reload failed"
    systemctl restart hv-proxy.service || die "failed to restart hv-proxy.service"
    sleep 1
    systemctl --no-pager --full status hv-proxy.service 2>&1 | sed -n '1,12p' || true
    printf '\nhv-proxy.service restarted with %s.\n' "$MODULE_NAME"
fi
