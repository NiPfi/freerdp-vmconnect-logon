#!/usr/bin/env bash
# Non-root friendly, read-only status helper for vmconnect-logon.
#
# Usage: verify.sh [PLUGIN_DIR]
#
# Optional PLUGIN_DIR defaults to /usr/lib/x86_64-linux-gnu/freerdp3/proxy
# (VMCONNECT_PLUGIN_DIR may also override it). Never prints proxy.ini contents
# or secret-looking environment values. Missing tools/permissions are skipped.
set -u

UNIT="hv-proxy.service"
PROXY_BIN="${VMCONNECT_PROXY_BIN:-/usr/bin/freerdp-proxy}"
PROXY_INI="/opt/hv-proxy/proxy.ini"
MODULE_NAME="vmconnect-logon"

usage() {
    printf 'Usage: %s [PLUGIN_DIR]\n' "$0"
}

if [ "$#" -gt 1 ]; then
    usage >&2
    exit 2
fi
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
esac

PLUGIN_DIR="${1:-${VMCONNECT_PLUGIN_DIR:-/usr/lib/x86_64-linux-gnu/freerdp3/proxy}}"
PLUGIN_SO="$PLUGIN_DIR/proxy-${MODULE_NAME}-plugin.so"
USER_NAME="$(id -un 2>/dev/null || printf 'unknown')"

trim() {
    local v="$1"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}

proxy_ini_has_module() {
    local path="$1" wanted="$2" line s section in_plugins=0 key val item
    local -a items
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        s="${line#"${line%%[![:space:]]*}"}"
        if [[ "$s" == \[*\] ]]; then
            section="${s:1:${#s}-2}"
            section="${section//[[:space:]]/}"
            if [ "${section,,}" = "plugins" ]; then
                in_plugins=1
            else
                in_plugins=0
            fi
            continue
        fi
        [ "$in_plugins" -eq 1 ] || continue
        [ -n "$s" ] || continue
        [[ "$s" == \#* || "$s" == \;* ]] && continue
        [[ "$s" == *=* ]] || continue
        key="$(trim "${s%%=*}")"
        [ "${key,,}" = "modules" ] || continue
        val="${s#*=}"
        IFS=',' read -r -a items <<< "$val"
        for item in "${items[@]}"; do
            item="$(trim "$item")"
            if [ "$item" = "$wanted" ]; then
                return 0
            fi
        done
    done < "$path"
    return 1
}

printf '== vmconnect-logon status (user: %s) ==\n' "$USER_NAME"

printf '\n-- proxy --\n'
if [ -x "$PROXY_BIN" ]; then
    printf 'binary: %s\n' "$PROXY_BIN"
    vout="$("$PROXY_BIN" --version 2>&1 || true)"
    vout="${vout//$'\r'/}"
    actual=""
    if [[ "$vout" =~ FreeRDP\ version:[[:space:]]*([^[:space:]]+) ]]; then
        actual="${BASH_REMATCH[1]}"
    fi
    if [[ "$actual" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'version: %s\n' "$actual"
    else
        printf 'version: unknown\n'
    fi
else
    printf 'binary: missing or not executable: %s\n' "$PROXY_BIN"
fi
if command -v dpkg-query >/dev/null 2>&1; then
    pkg_version="$(dpkg-query -W -f='${Version}' freerdp-proxy 2>/dev/null || true)"
    pkg_status="$(dpkg-query -W -f='${Status}' freerdp-proxy 2>/dev/null || true)"
    if [ -n "$pkg_version" ]; then
        printf 'package: freerdp-proxy %s (%s)\n' "$pkg_version" "$pkg_status"
    else
        printf 'package: freerdp-proxy not installed or unknown\n'
    fi
else
    printf 'package: dpkg-query not available (skipped)\n'
fi

printf '\n-- systemd (%s) --\n' "$UNIT"
if command -v systemctl >/dev/null 2>&1; then
    show="$(systemctl show "$UNIT" -p ActiveState -p SubState -p ExecStart -p Environment 2>/dev/null || true)"
    if [ -n "$show" ]; then
        printf '%s\n' "$show" | sed -E \
            's/\b([A-Za-z0-9_]*(SECRET|PASSWORD|PASSWD|TOKEN|CREDENTIAL|APIKEY)[A-Za-z0-9_]*)=[^ ]*/\1=<redacted>/gI'
    else
        printf 'systemctl show returned no data for %s\n' "$UNIT"
    fi
else
    printf 'systemctl not found (skipped)\n'
fi

printf '\n-- plugin --\n'
if [ -f "$PLUGIN_SO" ] && [ -s "$PLUGIN_SO" ]; then
    printf 'present: %s\n' "$PLUGIN_SO"
    if command -v stat >/dev/null 2>&1; then
        printf 'mode: %s size: %s bytes\n' \
            "$(stat -c '%a' "$PLUGIN_SO" 2>/dev/null || printf '?')" \
            "$(stat -c '%s' "$PLUGIN_SO" 2>/dev/null || printf '?')"
    fi
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$PLUGIN_SO" 2>/dev/null || printf 'sha256: unavailable\n'
    else
        printf 'sha256: sha256sum not available (skipped)\n'
    fi
elif [ -e "$PLUGIN_SO" ]; then
    printf 'empty file: %s\n' "$PLUGIN_SO"
else
    printf 'not installed: %s\n' "$PLUGIN_SO"
fi

printf '\n-- proxy.ini --\n'
if [ -r "$PROXY_INI" ]; then
    if proxy_ini_has_module "$PROXY_INI" "$MODULE_NAME"; then
        printf 'readable: %s; [Plugins] Modules contains %s\n' "$PROXY_INI" "$MODULE_NAME"
    else
        printf 'readable: %s; [Plugins] Modules does not contain %s\n' "$PROXY_INI" "$MODULE_NAME"
    fi
else
    printf 'not readable (or absent): %s (skipped as %s)\n' "$PROXY_INI" "$USER_NAME"
fi

printf '\n-- journal (%s, current boot) --\n' "$UNIT"
RELEVANT=""
JOURNAL_OK=0
if command -v journalctl >/dev/null 2>&1; then
    if journalctl -u "$UNIT" -b -n 1 --no-pager >/dev/null 2>&1; then
        JOURNAL_OK=1
        raw="$(journalctl -u "$UNIT" -b --no-pager -n 600 2>/dev/null || true)"
        RELEVANT="$(printf '%s\n' "$raw" \
            | grep -iE 'modules root directory|Loaded plugins|Successfully loaded proxy module|Successfully registered proxy plugin|proxy-vmconnect-logon|vmconnect-logon|Failed to load proxy module|Failed to load.*module|Failed to load.*plugin|Failed to register proxy plugin|Required plugin|incompatible|version mismatch' \
            | tail -n 20 || true)"
    else
        printf 'journal not readable for %s as %s (skipped)\n' "$UNIT" "$USER_NAME"
    fi
else
    printf 'journalctl not found (skipped)\n'
fi
if [ "$JOURNAL_OK" -eq 1 ]; then
    if [ -n "$RELEVANT" ]; then
        printf '%s\n' "$RELEVANT" | sed -E \
            's/\b([A-Za-z0-9_]*(SECRET|PASSWORD|PASSWD|TOKEN|CREDENTIAL|APIKEY)[A-Za-z0-9_]*)=[^ ]*/\1=<redacted>/gI'
    else
        printf 'no matching journal lines in current boot\n'
    fi
fi

printf '\n-- classification --\n'
CLASSIFICATION="no evidence"
if [ -n "$RELEVANT" ]; then
    if printf '%s\n' "$RELEVANT" | grep -qiE \
        "Successfully loaded proxy module '?${MODULE_NAME}'?|Successfully registered proxy plugin '?${MODULE_NAME}'?|Loaded plugins:.*${MODULE_NAME}|\\[vmconnect-logon\\] registered"; then
        CLASSIFICATION="module-load-evidence found"
    elif printf '%s\n' "$RELEVANT" | grep -qiE \
        "Failed to load proxy module|Failed to register proxy plugin|Failed to load.*(proxy-)?${MODULE_NAME}|Failed to load.*(module|plugin)|Required plugin.*${MODULE_NAME}|${MODULE_NAME}.*(fail|incompat|refus)|incompatible|version mismatch"; then
        CLASSIFICATION="version refusal"
    fi
fi
printf 'CLASSIFICATION: %s\n' "$CLASSIFICATION"
exit 0
