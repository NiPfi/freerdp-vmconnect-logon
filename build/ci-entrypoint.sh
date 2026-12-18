#!/usr/bin/env bash
# CI/local entrypoint to run INSIDE Ubuntu 26.10 (e.g. ubuntu:26.10 container)
# as root. Installs the distro packages under test, builds the module, runs the
# tests, packages the bundle, and writes out/ci-metadata.env for the workflow.
#
# GitHub-hosted runner (no proxy):
#   docker run --rm -v "$PWD:/work" -w /work ubuntu:26.10 \
#     bash build/ci-entrypoint.sh
#
# Local machine behind an HTTP proxy (standard env vars, no hardcoded hosts):
#   docker run --rm \
#     -e http_proxy -e https_proxy -e no_proxy \
#     -e HTTP_PROXY -e HTTPS_PROXY -e NO_PROXY \
#     -v "$PWD:/work" -w /work ubuntu:26.10 \
#     bash build/ci-entrypoint.sh
#
# Arguments are forwarded to build/build-in-container.sh (e.g.
# --allow-missing-tests for local prototyping; CI passes none and is strict).

set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "${script_dir}/.." && pwd)
cd "${repo_root}"

die() {
	echo "ERROR: $*" >&2
	exit 1
}

[ "$(id -u)" -eq 0 ] || die "ci-entrypoint.sh must run as root inside the container"

# ---------------------------------------------------------------------------
# Install dependencies from the Ubuntu 26.10 archive. Proxy comes only from
# standard environment variables if present; GitHub runners need none.
# ---------------------------------------------------------------------------
apt_opts=()
proxy_http="${http_proxy:-${HTTP_PROXY:-}}"
proxy_https="${https_proxy:-${HTTPS_PROXY:-}}"
if [ -n "${proxy_http}" ]; then
	apt_opts+=("-o" "Acquire::http::Proxy=${proxy_http}")
fi
if [ -n "${proxy_https}" ]; then
	apt_opts+=("-o" "Acquire::https::Proxy=${proxy_https}")
fi

export DEBIAN_FRONTEND=noninteractive
apt-get "${apt_opts[@]}" update -qq
apt-get "${apt_opts[@]}" install -y --no-install-recommends \
	ca-certificates \
	freerdp-proxy \
	freerdp3-dev \
	gcc \
	libc6-dev \
	binutils \
	file \
	pkg-config \
	python3 \
	openssl \
	iproute2

# ---------------------------------------------------------------------------
# Build, tests, package bundle.
# ---------------------------------------------------------------------------
bash build/build-in-container.sh "$@"
bash build/package-bundle.sh

# ---------------------------------------------------------------------------
# Channel tooling tests and manifest validation.
# ---------------------------------------------------------------------------
echo "== Running channel tool tests =="
python3 -B -m unittest discover -s tests -p 'test_channel_tool.py'
python3 scripts/channel_tool.py validate --manifest channels/candidate.json
python3 scripts/channel_tool.py validate --manifest channels/stable.json

# ---------------------------------------------------------------------------
# Metadata consumed by the GitHub Actions workflow.
# ---------------------------------------------------------------------------
# shellcheck disable=SC1091
set -a
. out/manifest.env
set +a

pkg_version=$(dpkg-query -W -f='${Version}' freerdp-proxy)
[ -n "${pkg_version}" ] || die "could not determine freerdp-proxy package version"

proxy_version=$(freerdp-proxy --version 2>&1 |
	sed -n 's/.*FreeRDP version:[[:space:]]*//p' |
	head -n1 | tr -d '\r' | awk '{print $1}')
[ -n "${proxy_version}" ] || die "could not parse upstream version from freerdp-proxy --version"
[ "${proxy_version}" = "${BUILT_VERSION}" ] || \
	die "upstream version ${proxy_version} != manifest BUILT_VERSION ${BUILT_VERSION}"

cat > out/ci-metadata.env <<EOF
FREERDP_PACKAGE=freerdp-proxy
FREERDP_PACKAGE_VERSION=${pkg_version}
FREERDP_VERSION=${proxy_version}
BUILT_VERSION=${BUILT_VERSION}
ABI_SERIES=${ABI_SERIES}
ALLOW_SAME_MINOR=${ALLOW_SAME_MINOR}
EOF

echo "== out/ci-metadata.env =="
cat out/ci-metadata.env
echo "== out/ =="
ls -l out

echo "== ci-entrypoint: OK =="
