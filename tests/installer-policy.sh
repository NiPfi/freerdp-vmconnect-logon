#!/usr/bin/env bash
# Installer policy tests for deploy/install.sh.
#
# Builds temporary fake bundles (dummy ELF-ish plugin, real SHA256SUMS,
# manifest.env variants, fake freerdp-proxy binaries) and runs the installer
# against temporary proxy/plugin paths via VMCONNECT_PROXY_BIN and
# VMCONNECT_PLUGIN_DIR. Must run as root in the test container; no sudo inside.
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/../deploy/install.sh" ]; then
    INSTALL_SH="$SCRIPT_DIR/../deploy/install.sh"
elif [ -f "$SCRIPT_DIR/../install.sh" ]; then
    INSTALL_SH="$SCRIPT_DIR/../install.sh"
elif [ -f "$SCRIPT_DIR/install.sh" ]; then
    INSTALL_SH="$SCRIPT_DIR/install.sh"
else
    printf 'ERROR: cannot locate install.sh (looked next to %s and in ../deploy)\n' "$SCRIPT_DIR" >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    printf 'ERROR: installer-policy.sh must run as root (no sudo inside)\n' >&2
    exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vmconnect-installer-policy.XXXXXX")"
cleanup() {
    rm -rf -- "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

PASS=0
FAIL=0
CASE_ID=0
LAST_RC=0

pass() { printf 'PASS: %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL: %s\n' "$*"; FAIL=$((FAIL + 1)); }

new_case() {
    CASE_ID=$((CASE_ID + 1))
    CASE_DIR="$(mktemp -d "$WORK/case.XXXXXX")"
    BUNDLE="$CASE_DIR/bundle"
    PLUGIN_DIR="$CASE_DIR/plugin"
    PROXY="$CASE_DIR/fake-freerdp-proxy"
    LOG="$CASE_DIR/output.log"
    INSTALLED="$PLUGIN_DIR/proxy-vmconnect-logon-plugin.so"
    mkdir -p "$BUNDLE" "$PLUGIN_DIR"
    chmod 0777 "$PLUGIN_DIR"
    cp -- "$INSTALL_SH" "$BUNDLE/install.sh"
    chmod 0755 "$BUNDLE/install.sh"
    printf '\177ELF\002\001\001\000dummy vmconnect-logon plugin payload case %s\n' "$CASE_ID" \
        > "$BUNDLE/proxy-vmconnect-logon-plugin.so"
}

write_manifest() {
    local built="$1" abi="$2" allow="${3:-}"
    {
        printf 'BUILT_VERSION=%s\n' "$built"
        printf 'ABI_SERIES=%s\n' "$abi"
        if [ -n "$allow" ]; then
            printf 'ALLOW_SAME_MINOR=%s\n' "$allow"
        fi
    } > "$BUNDLE/manifest.env"
}

write_sums() {
    ( cd "$BUNDLE" && sha256sum proxy-vmconnect-logon-plugin.so manifest.env > SHA256SUMS )
}

write_proxy_version() {
    local version="$1"
    cat > "$PROXY" <<EOF
#!/bin/sh
printf '[INFO][com.freerdp.proxy.server] - [main]: freerdp-proxy version info:\n'
printf '[INFO][com.freerdp.proxy.server] - [main]: \tFreeRDP version: %s\n' '$version'
EOF
    chmod 0755 "$PROXY"
}

write_proxy_raw() {
    printf '%s\n' "$1" > "$PROXY"
    chmod 0755 "$PROXY"
}

run_install() {
    VMCONNECT_PROXY_BIN="$PROXY" VMCONNECT_PLUGIN_DIR="$PLUGIN_DIR" \
        bash "$BUNDLE/install.sh" "$@" > "$LOG" 2>&1
    LAST_RC=$?
}

show_log() {
    sed 's/^/    | /' "$LOG" 2>/dev/null || true
}

expect_rc() {
    local name="$1" want="$2"
    if [ "$want" = "0" ]; then
        if [ "$LAST_RC" -eq 0 ]; then
            pass "$name: exit 0"
        else
            fail "$name: expected exit 0, got $LAST_RC"
            show_log
        fi
    else
        if [ "$LAST_RC" -ne 0 ]; then
            pass "$name: rejected (exit $LAST_RC)"
        else
            fail "$name: expected nonzero exit, got 0"
            show_log
        fi
    fi
}

expect_installed() {
    local name="$1"
    if [ -f "$INSTALLED" ]; then
        pass "$name: plugin installed"
    else
        fail "$name: plugin not installed at $INSTALLED"
        show_log
        return
    fi
    if cmp -s "$BUNDLE/proxy-vmconnect-logon-plugin.so" "$INSTALLED"; then
        pass "$name: installed content matches bundle"
    else
        fail "$name: installed content differs from bundle"
    fi
    local mode
    mode="$(stat -c '%a' "$INSTALLED" 2>/dev/null || echo unknown)"
    if [ "$mode" = "755" ]; then
        pass "$name: installed mode is 755"
    else
        fail "$name: expected mode 755, got $mode"
    fi
}

expect_not_installed() {
    local name="$1"
    if [ ! -e "$INSTALLED" ]; then
        pass "$name: no plugin installed"
    else
        fail "$name: plugin unexpectedly installed at $INSTALLED"
        show_log
    fi
    if [ -z "$(ls -A "$PLUGIN_DIR" 2>/dev/null)" ]; then
        pass "$name: plugin directory left empty"
    else
        fail "$name: plugin directory not empty"
        ls -la "$PLUGIN_DIR" 2>/dev/null | sed 's/^/    | /' || true
    fi
}

expect_output() {
    local name="$1" pattern="$2"
    if grep -qiE -- "$pattern" "$LOG"; then
        pass "$name: output matches /$pattern/"
    else
        fail "$name: output missing /$pattern/"
        show_log
    fi
}

# --- 1: exact version match installs plugin (ALLOW_SAME_MINOR omitted -> 0) ---
new_case
write_manifest 3.33.1 3.33
write_sums
write_proxy_version 3.33.1
run_install
expect_rc "exact match" 0
expect_installed "exact match"
expect_output "exact match" "Installed .*$INSTALLED"

# --- 2: same minor, ALLOW_SAME_MINOR=1 installs with rebuild-recommended text ---
new_case
write_manifest 3.33.1 3.33 1
write_sums
write_proxy_version 3.33.2
run_install
expect_rc "same minor allowed" 0
expect_installed "same minor allowed"
expect_output "same minor allowed" "rebuild[ -]recommended"

# --- 3: same minor, ALLOW_SAME_MINOR=0 rejects ---
new_case
write_manifest 3.33.1 3.33 0
write_sums
write_proxy_version 3.33.2
run_install
expect_rc "same minor denied" 1
expect_not_installed "same minor denied"

# --- 4: different minor rejects even with ALLOW_SAME_MINOR=1 ---
new_case
write_manifest 3.33.1 3.33 1
write_sums
write_proxy_version 3.34.0
run_install
expect_rc "different minor" 1
expect_not_installed "different minor"

# --- 5: malformed proxy version output rejects ---
new_case
write_manifest 3.33.1 3.33 1
write_sums
write_proxy_raw "FreeRDP version: banana"
run_install
expect_rc "malformed proxy version" 1
expect_not_installed "malformed proxy version"

# --- 6: missing proxy version rejects ---
new_case
write_manifest 3.33.1 3.33 1
write_sums
write_proxy_raw "freerdp-proxy: no version information available"
run_install
expect_rc "missing proxy version" 1
expect_not_installed "missing proxy version"

# --- 7: bad plugin checksum rejects before install ---
new_case
write_manifest 3.33.1 3.33 1
write_sums
write_proxy_version 3.33.1
printf '\ncorrupted after SHA256SUMS was generated\n' \
    >> "$BUNDLE/proxy-vmconnect-logon-plugin.so"
run_install
expect_rc "bad checksum" 1
expect_not_installed "bad checksum"
expect_output "bad checksum" "FAILED|checksum"

# --- 8: manifest ABI mismatch rejects ---
new_case
write_manifest 3.33.1 3.34 1
write_sums
write_proxy_version 3.33.1
run_install
expect_rc "manifest ABI mismatch" 1
expect_not_installed "manifest ABI mismatch"

# --- 9: manifest bad ALLOW_SAME_MINOR value rejects ---
new_case
write_manifest 3.33.1 3.33 maybe
write_sums
write_proxy_version 3.33.1
run_install
expect_rc "manifest bad allow value" 1
expect_not_installed "manifest bad allow value"

# --- 10: manifest unknown key rejects ---
new_case
write_manifest 3.33.1 3.33 1
printf 'EXTRA_KEY=1\n' >> "$BUNDLE/manifest.env"
write_sums
write_proxy_version 3.33.1
run_install
expect_rc "manifest unknown key" 1
expect_not_installed "manifest unknown key"

# --- 11: manifest duplicate key rejects ---
new_case
write_manifest 3.33.1 3.33 1
printf 'BUILT_VERSION=3.33.1\n' >> "$BUNDLE/manifest.env"
write_sums
write_proxy_version 3.33.1
run_install
expect_rc "manifest duplicate key" 1
expect_not_installed "manifest duplicate key"

# --- 12: --check-only compatible exact: exit 0, no writes ---
new_case
write_manifest 3.33.1 3.33 0
write_sums
write_proxy_version 3.33.1
run_install --check-only
expect_rc "check-only exact" 0
expect_output "check-only exact" "check-only:.*would install"
expect_not_installed "check-only exact"

# --- 13: --check-only same minor allowed: exit 0 with rebuild note, no writes ---
new_case
write_manifest 3.33.1 3.33 1
write_sums
write_proxy_version 3.33.2
run_install --check-only
expect_rc "check-only same minor allowed" 0
expect_output "check-only same minor allowed" "rebuild[ -]recommended"
expect_not_installed "check-only same minor allowed"

# --- 14: --check-only incompatible: nonzero, no writes ---
new_case
write_manifest 3.33.1 3.33 1
write_sums
write_proxy_version 3.34.0
run_install --check-only
expect_rc "check-only incompatible" 1
expect_not_installed "check-only incompatible"

printf '== installer policy: %d passed, %d failed ==\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
    printf 'RESULT: FAIL\n'
    exit 1
fi
printf 'RESULT: PASS\n'
