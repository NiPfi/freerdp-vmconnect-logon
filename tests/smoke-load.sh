#!/usr/bin/env bash
# Smoke test: load proxy-vmconnect-logon-plugin.so with the stock freerdp-proxy
# in a temporary cwd, on dynamically chosen high TCP ports, unprivileged.
#
# Usage: smoke-load.sh [PLUGIN_SO]
#
# Default plugin path:
#   <script-dir>/proxy-vmconnect-logon-plugin.so   (bundle layout)
#   else <script-dir>/../out/proxy-vmconnect-logon-plugin.so  (repo layout)
#
# Test hook (container/CI only):
#   VMCONNECT_PROXY_BIN  override freerdp-proxy binary (default /usr/bin/freerdp-proxy)
#
# Never touches system dirs, vsock, /etc, /opt/hv-proxy, or the running service.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROXY_BIN="${VMCONNECT_PROXY_BIN:-/usr/bin/freerdp-proxy}"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

if [ "$#" -gt 1 ]; then
    printf 'Usage: %s [PLUGIN_SO]\n' "$0" >&2
    exit 2
fi

if [ "$#" -eq 1 ]; then
    PLUGIN="$1"
elif [ -f "$SCRIPT_DIR/proxy-vmconnect-logon-plugin.so" ]; then
    PLUGIN="$SCRIPT_DIR/proxy-vmconnect-logon-plugin.so"
else
    PLUGIN="$SCRIPT_DIR/../out/proxy-vmconnect-logon-plugin.so"
fi

[ -f "$PLUGIN" ] || die "plugin not found: $PLUGIN"
[ -s "$PLUGIN" ] || die "plugin is empty: $PLUGIN"
PLUGIN="$(cd -- "$(dirname -- "$PLUGIN")" && pwd)/$(basename -- "$PLUGIN")"

[ -x "$PROXY_BIN" ] || die "stock freerdp-proxy not found or not executable: $PROXY_BIN"

for cmd in openssl python3 ss timeout mktemp grep sed; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

workdir="$(mktemp -d "${TMPDIR:-/tmp}/vmconnect-smoke.XXXXXX")"
pid=""

cleanup() {
    local rc=$?
    trap - EXIT
    if [ -n "${pid:-}" ] && kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        sleep 0.2
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    if [ -n "${workdir:-}" ] && [ -d "$workdir" ]; then
        rm -rf -- "$workdir" 2>/dev/null || true
    fi
    exit "$rc"
}
trap cleanup EXIT

smoke_fail() {
    printf 'SMOKE_FAIL: %s\n' "$*" >&2
    if [ -n "${workdir:-}" ] && [ -f "$workdir/proxy.log" ]; then
        printf '%s\n' '--- proxy log ---' >&2
        cat "$workdir/proxy.log" >&2 || true
    fi
    exit 1
}

mkdir -p \
    "$workdir/lib/x86_64-linux-gnu/freerdp3/proxy" \
    "$workdir/home" \
    "$workdir/tmp"
cp -- "$PLUGIN" "$workdir/lib/x86_64-linux-gnu/freerdp3/proxy/proxy-vmconnect-logon-plugin.so"
chmod 0755 "$workdir/lib/x86_64-linux-gnu/freerdp3/proxy/proxy-vmconnect-logon-plugin.so"

if ! timeout 30s openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$workdir/key.pem" -out "$workdir/cert.pem" \
    -days 1 -subj "/CN=localhost" >/dev/null 2>&1; then
    smoke_fail "failed to generate temporary TLS certificate with openssl"
fi

ports="$(python3 - <<'PY'
import socket


def free_port():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]
    finally:
        s.close()


server = free_port()
target = free_port()
while target == server:
    target = free_port()
print(server, target)
PY
)"
read -r SERVER_PORT TARGET_PORT <<< "$ports"
if [[ ! "$SERVER_PORT" =~ ^[0-9]+$ ]] || [[ ! "$TARGET_PORT" =~ ^[0-9]+$ ]]; then
    smoke_fail "failed to choose free TCP ports"
fi

python3 - "$workdir" "$SERVER_PORT" "$TARGET_PORT" <<'PY'
import sys

work, server_port, target_port = sys.argv[1], sys.argv[2], sys.argv[3]
config = f"""[Server]
Host=127.0.0.1
Port={server_port}
SamFile=

[Target]
Host=127.0.0.1
Port={target_port}
FixedTarget=true
TlsSecLevel=1

[Codecs]
RFX=true
NSC=true

[Channels]
GFX=true
DisplayControl=true
Clipboard=true
AudioInput=true
AudioOutput=true
DeviceRedirection=true
VideoRedirection=true
CameraRedirection=true
RemoteApp=false
PassthroughIsBlacklist=true
Passthrough=
Intercept=

[Input]
Keyboard=true
Mouse=true
Multitouch=true

[Security]
ServerTlsSecurity=true
ServerNlaSecurity=false
ServerExtSecurity=false
ServerRdpSecurity=true
ClientTlsSecurity=true
ClientNlaSecurity=true
ClientExtSecurity=true
ClientRdpSecurity=true
ClientAllowFallbackToTls=true

[Plugins]
Modules=vmconnect-logon
Required=

[Certificates]
CertificateFile={work}/cert.pem
PrivateKeyFile={work}/key.pem
"""
with open(work + "/config.ini", "w", encoding="utf-8") as f:
    f.write(config)
PY

cd "$workdir"
HOME="$workdir/home" TMPDIR="$workdir/tmp" WLOG_LEVEL=INFO \
    "$PROXY_BIN" "$workdir/config.ini" > "$workdir/proxy.log" 2>&1 &
pid=$!

# Wait for the proxy to listen on its temporary port (max ~10s).
listen_ok=0
deadline=$((SECONDS + 10))
while [ "$SECONDS" -lt "$deadline" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
        break
    fi
    if ss -ltnp 2>/dev/null | grep -qE ":${SERVER_PORT}[[:space:]].*pid=${pid},"; then
        listen_ok=1
        break
    fi
    sleep 0.2
done

if ! kill -0 "$pid" 2>/dev/null; then
    pid=""
    smoke_fail "proxy exited before listening on 127.0.0.1:${SERVER_PORT}"
fi
if [ "$listen_ok" -ne 1 ]; then
    smoke_fail "proxy did not listen on 127.0.0.1:${SERVER_PORT} within 10s"
fi

# Let startup logging settle briefly before stopping the proxy.
sleep 0.5

kill -TERM "$pid" 2>/dev/null || true
deadline=$((SECONDS + 5))
while kill -0 "$pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
    sleep 0.1
done
if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    pid=""
    smoke_fail "proxy did not stop on SIGTERM within 5s"
fi
set +e
wait "$pid"
proxy_rc=$?
set -e
pid=""

log="$workdir/proxy.log"
missing=0
for msg in \
    "Successfully loaded proxy module 'vmconnect-logon'" \
    "Successfully registered proxy plugin 'vmconnect-logon'" \
    "[vmconnect-logon] registered" \
    "[vmconnect-logon] unloaded"; do
    if ! grep -Fq -- "$msg" "$log"; then
        printf 'SMOKE_FAIL: missing log line: %s\n' "$msg" >&2
        missing=1
    fi
done
if [ "$missing" -ne 0 ]; then
    smoke_fail "plugin load/registration/unload evidence incomplete (proxy exit $proxy_rc)"
fi
if [ "$proxy_rc" -ne 0 ] && [ "$proxy_rc" -ne 143 ]; then
    smoke_fail "proxy exited with unexpected status $proxy_rc after SIGTERM"
fi

rm -rf -- "$workdir"
workdir=""

printf 'PASS: vmconnect-logon loaded, registered and unloaded cleanly with %s\n' "$PROXY_BIN"
