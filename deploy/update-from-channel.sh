#!/bin/sh
# update-from-channel.sh - update the vmconnect-logon FreeRDP proxy module from a
# candidate/stable release channel manifest.
#
# Intended for canary/stable Ubuntu VMs. Run as root (or use --dry-run to inspect
# the selected build without changing anything).
#
# Assumptions:
#   * This script lives in a deployment checkout/copy so that its sibling
#     scripts/channel_tool.py exists at <script dir>/../scripts/channel_tool.py
#     (REPO_ROOT/scripts/channel_tool.py). Deploy channel_tool.py alongside it.
#   * python3, curl, tar, sha256sum and dpkg-query are installed.
#   * /usr/bin/freerdp-proxy exists and `freerdp-proxy --version` reports the
#     upstream FreeRDP version (X.Y.Z).
#   * The installed FreeRDP proxy package is `freerdp-proxy` (fallback
#     `freerdp3-proxy`); its dpkg version is passed as freerdp_package.
#   * The FreeRDP proxy is managed by systemd as hv-proxy.service.
#   * [Plugins] Modules=vmconnect-logon is already configured in
#     /opt/hv-proxy/proxy.ini by provisioning. This script NEVER modifies
#     /opt/hv-proxy/proxy.ini.
#   * The release artifact is vmconnect-logon-module.tar.gz, referenced by the
#     selected manifest record's artifact_url, and contains top-level directory
#     vmconnect-module/ with: proxy-vmconnect-logon-plugin.so, manifest.env,
#     SHA256SUMS, install.sh, smoke-test.sh.
#
# Flow: resolve -> (dry-run stop) -> download -> verify sha256 -> extract ->
# smoke-test.sh (non-destructive) -> install.sh (without restart) ->
# systemctl restart hv-proxy.service (unless --no-restart) -> sync.
#
# Exit status: 0 on success or no compatible build (safe timer no-op),
# 1 on operational failure, 2 on usage error.

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(dirname -- "$SCRIPT_DIR")
CHANNEL_TOOL="$REPO_ROOT/scripts/channel_tool.py"

CHANNEL="stable"
MANIFEST_URL=""
PIN=""
DRY_RUN=0
RESTART=1
TMP_WORK=""

usage() {
    cat <<'EOF'
Usage: update-from-channel.sh [options]

Options:
  --channel stable|candidate  Channel to update from (default: stable)
  --manifest-url URL          Manifest URL (default: raw GitHub manifest for channel)
  --pin BUILD_ID              Only install this exact build_id (if compatible)
  --dry-run                   Print selected build summary and exit without changes
  --restart-hv-proxy          Restart hv-proxy.service after install (default)
  --no-restart               Do not restart hv-proxy.service after install
  -h, --help                  Show this help
EOF
}

die() {
    echo "update-from-channel: error: $*" >&2
    exit 1
}

cleanup() {
    if [ -n "$TMP_WORK" ] && [ -d "$TMP_WORK" ]; then
        rm -rf -- "$TMP_WORK"
    fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

while [ "$#" -gt 0 ]; do
    case "$1" in
        --channel)
            [ "$#" -ge 2 ] || { usage >&2; exit 2; }
            CHANNEL=$2
            shift 2
            ;;
        --channel=*)
            CHANNEL=${1#--channel=}
            shift
            ;;
        --manifest-url)
            [ "$#" -ge 2 ] || { usage >&2; exit 2; }
            MANIFEST_URL=$2
            shift 2
            ;;
        --manifest-url=*)
            MANIFEST_URL=${1#--manifest-url=}
            shift
            ;;
        --pin)
            [ "$#" -ge 2 ] || { usage >&2; exit 2; }
            PIN=$2
            shift 2
            ;;
        --pin=*)
            PIN=${1#--pin=}
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --restart-hv-proxy)
            RESTART=1
            shift
            ;;
        --no-restart)
            RESTART=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "update-from-channel: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "$CHANNEL" in
    stable|candidate) ;;
    *)
        echo "update-from-channel: invalid --channel: $CHANNEL (expected stable or candidate)" >&2
        exit 2
        ;;
esac

if [ -z "$MANIFEST_URL" ]; then
    MANIFEST_URL="https://raw.githubusercontent.com/NiPfi/freerdp-vmconnect-logon/main/channels/${CHANNEL}.json"
fi

if [ "$DRY_RUN" -ne 1 ]; then
    if [ "$(id -u)" -ne 0 ]; then
        die "must be run as root (or use --dry-run)"
    fi
fi

for tool in python3 curl tar sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done
[ -f "$CHANNEL_TOOL" ] || die "channel_tool.py not found at $CHANNEL_TOOL (deploy scripts/ alongside this script)"
[ -r "$CHANNEL_TOOL" ] || die "channel_tool.py not readable at $CHANNEL_TOOL"

# --- Detect installed FreeRDP proxy and its package version -----------------
[ -x /usr/bin/freerdp-proxy ] || die "/usr/bin/freerdp-proxy not found or not executable"

version_output=$(/usr/bin/freerdp-proxy --version 2>&1 || true)
FREERDP_VERSION=$(printf '%s\n' "$version_output" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
if [ -z "$FREERDP_VERSION" ]; then
    die "could not parse upstream FreeRDP version from 'freerdp-proxy --version'"
fi

PACKAGE_NAME=""
FREERDP_PACKAGE_VERSION=""
for candidate_pkg in freerdp-proxy freerdp3-proxy; do
    if pkg_version=$(dpkg-query -W -f='${Version}' "$candidate_pkg" 2>/dev/null) && [ -n "$pkg_version" ]; then
        PACKAGE_NAME=$candidate_pkg
        FREERDP_PACKAGE_VERSION=$pkg_version
        break
    fi
done
[ -n "$PACKAGE_NAME" ] || die "neither freerdp-proxy nor freerdp3-proxy is installed according to dpkg-query"

# --- Fetch and validate manifest -------------------------------------------
TMP_BASE=${TMPDIR:-/tmp}
TMP_WORK=$(mktemp -d "${TMP_BASE%/}/vmconnect-channel.XXXXXX") || die "mktemp failed"
MANIFEST_FILE="$TMP_WORK/manifest.json"

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$MANIFEST_FILE" "$MANIFEST_URL" \
    || die "failed to download manifest from $MANIFEST_URL"

python3 "$CHANNEL_TOOL" validate --manifest "$MANIFEST_FILE" >/dev/null \
    || die "manifest validation failed for $MANIFEST_URL"

manifest_channel=$(python3 - "$MANIFEST_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    print(json.load(handle)["channel"])
PY
)
if [ "$manifest_channel" != "$CHANNEL" ]; then
    die "manifest channel '$manifest_channel' does not match requested channel '$CHANNEL'"
fi

# --- Resolve compatible build ----------------------------------------------
if [ -n "$PIN" ]; then
    set -- resolve --manifest "$MANIFEST_FILE" \
        --freerdp-version "$FREERDP_VERSION" \
        --freerdp-package "$FREERDP_PACKAGE_VERSION" \
        --build-id "$PIN"
else
    set -- resolve --manifest "$MANIFEST_FILE" \
        --freerdp-version "$FREERDP_VERSION" \
        --freerdp-package "$FREERDP_PACKAGE_VERSION"
fi

set +e
resolved_json=$(python3 "$CHANNEL_TOOL" "$@" 2>"$TMP_WORK/resolve.err")
resolve_rc=$?
set -e

if [ "$resolve_rc" -eq 1 ]; then
    if [ -n "$PIN" ]; then
        echo "No compatible build for pinned build_id '$PIN' (FreeRDP $FREERDP_VERSION, $PACKAGE_NAME $FREERDP_PACKAGE_VERSION) on $CHANNEL channel; nothing to do."
    else
        echo "No compatible build for FreeRDP $FREERDP_VERSION ($PACKAGE_NAME $FREERDP_PACKAGE_VERSION) on $CHANNEL channel; nothing to do."
    fi
    exit 0
elif [ "$resolve_rc" -ne 0 ]; then
    cat "$TMP_WORK/resolve.err" >&2 || true
    die "failed to resolve build from $CHANNEL manifest (channel_tool exit $resolve_rc)"
fi

RECORD_FILE="$TMP_WORK/record.json"
printf '%s\n' "$resolved_json" > "$RECORD_FILE"

record_field() {
    python3 - "$RECORD_FILE" "$1" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    record = json.load(handle)
value = record.get(sys.argv[2])
if value is None:
    print("")
else:
    print(value)
PY
}

BUILD_ID=$(record_field build_id)
ARTIFACT_URL=$(record_field artifact_url)
EXPECTED_SHA256=$(record_field sha256)
RECORD_FREERDP_VERSION=$(record_field freerdp_version)
RECORD_FREERDP_PACKAGE=$(record_field freerdp_package)
RECORD_ABI_SERIES=$(record_field abi_series)

[ -n "$BUILD_ID" ] || die "resolved record has empty build_id"
[ -n "$ARTIFACT_URL" ] || die "resolved record has empty artifact_url"
[ -n "$EXPECTED_SHA256" ] || die "resolved record has empty sha256"

if [ "$DRY_RUN" -eq 1 ]; then
    echo "dry-run: channel=$CHANNEL build_id=$BUILD_ID"
    echo "dry-run: local FreeRDP=$FREERDP_VERSION package=$PACKAGE_NAME version=$FREERDP_PACKAGE_VERSION"
    echo "dry-run: record FreeRDP=$RECORD_FREERDP_VERSION package=$RECORD_FREERDP_PACKAGE abi_series=$RECORD_ABI_SERIES"
    echo "dry-run: artifact_url=$ARTIFACT_URL"
    echo "dry-run: sha256=$EXPECTED_SHA256"
    echo "dry-run: no changes made"
    exit 0
fi

# --- Download and verify artifact ------------------------------------------
ARTIFACT_FILE="$TMP_WORK/vmconnect-logon-module.tar.gz"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$ARTIFACT_FILE" "$ARTIFACT_URL" \
    || die "failed to download artifact for $BUILD_ID"

ACTUAL_SHA256=$(sha256sum "$ARTIFACT_FILE" | awk '{print $1}')
if [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
    die "sha256 mismatch for $BUILD_ID: expected $EXPECTED_SHA256 got $ACTUAL_SHA256"
fi

# Reject absolute paths and parent-directory traversal before extracting.
if tar -tzf "$ARTIFACT_FILE" | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
    die "artifact archive contains unsafe paths"
fi

EXTRACT_DIR="$TMP_WORK/extract"
mkdir -p "$EXTRACT_DIR"
tar -xzf "$ARTIFACT_FILE" -C "$EXTRACT_DIR" || die "failed to extract artifact"

BUNDLE_DIR="$EXTRACT_DIR/vmconnect-module"
if [ ! -d "$BUNDLE_DIR" ] || [ -L "$BUNDLE_DIR" ]; then
    die "artifact archive must contain top-level directory vmconnect-module/"
fi

for required_file in proxy-vmconnect-logon-plugin.so manifest.env SHA256SUMS install.sh smoke-test.sh; do
    if [ ! -f "$BUNDLE_DIR/$required_file" ]; then
        die "artifact bundle is missing required file: $required_file"
    fi
done
if [ -L "$BUNDLE_DIR/proxy-vmconnect-logon-plugin.so" ] || [ -L "$BUNDLE_DIR/install.sh" ] || [ -L "$BUNDLE_DIR/smoke-test.sh" ]; then
    die "artifact bundle contains unexpected symlinks"
fi
chmod +x "$BUNDLE_DIR/install.sh" "$BUNDLE_DIR/smoke-test.sh" 2>/dev/null || true

# --- Smoke test, install, restart ------------------------------------------
echo "Running bundle smoke-test.sh for $BUILD_ID..."
if [ -x "$BUNDLE_DIR/smoke-test.sh" ]; then
    (cd "$BUNDLE_DIR" && ./smoke-test.sh) || die "bundle smoke-test.sh failed for $BUILD_ID"
else
    (cd "$BUNDLE_DIR" && sh ./smoke-test.sh) || die "bundle smoke-test.sh failed for $BUILD_ID"
fi

echo "Installing build $BUILD_ID..."
if [ -x "$BUNDLE_DIR/install.sh" ]; then
    (cd "$BUNDLE_DIR" && ./install.sh) || die "bundle install.sh failed for $BUILD_ID"
else
    (cd "$BUNDLE_DIR" && sh ./install.sh) || die "bundle install.sh failed for $BUILD_ID"
fi

if [ "$RESTART" -eq 1 ]; then
    echo "Restarting hv-proxy.service..."
    systemctl restart hv-proxy.service || die "failed to restart hv-proxy.service"
else
    echo "Skipping hv-proxy.service restart (--no-restart)"
fi

sync

echo "installed build_id: $BUILD_ID (channel: $CHANNEL)"
