#!/usr/bin/env bash
# Package the built module into the release bundle and tarball.
#
# Inputs (must already exist from build/build-in-container.sh):
#   out/proxy-vmconnect-logon-plugin.so
#   out/manifest.env
#   deploy/install.sh
#   tests/smoke-load.sh
# Optional:
#   deploy/README.md or README.md (included as vmconnect-module/README.md)
#
# Outputs:
#   out/vmconnect-module/
#     proxy-vmconnect-logon-plugin.so
#     manifest.env
#     install.sh
#     smoke-test.sh        (copy of tests/smoke-load.sh)
#     README.md            (if present)
#     SHA256SUMS           (relative names, covers plugin + manifest.env)
#   out/vmconnect-logon-module.tar.gz  (top-level directory: vmconnect-module/)

set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "${script_dir}/.." && pwd)
out_dir="${repo_root}/out"
bundle_dir="${out_dir}/vmconnect-module"
tarball_path="${out_dir}/vmconnect-logon-module.tar.gz"

die() {
	echo "ERROR: $*" >&2
	exit 1
}

require_file() {
	local path="$1"
	[ -f "${path}" ] || die "required file missing: ${path}"
}

require_file "${out_dir}/proxy-vmconnect-logon-plugin.so"
require_file "${out_dir}/manifest.env"
require_file "${repo_root}/deploy/install.sh"
require_file "${repo_root}/tests/smoke-load.sh"

rm -rf "${bundle_dir}"
mkdir -p "${bundle_dir}"

install -m 0755 "${out_dir}/proxy-vmconnect-logon-plugin.so" "${bundle_dir}/proxy-vmconnect-logon-plugin.so"
install -m 0644 "${out_dir}/manifest.env" "${bundle_dir}/manifest.env"
install -m 0755 "${repo_root}/deploy/install.sh" "${bundle_dir}/install.sh"
install -m 0755 "${repo_root}/tests/smoke-load.sh" "${bundle_dir}/smoke-test.sh"

if [ -f "${repo_root}/deploy/README.md" ]; then
	install -m 0644 "${repo_root}/deploy/README.md" "${bundle_dir}/README.md"
elif [ -f "${repo_root}/README.md" ]; then
	install -m 0644 "${repo_root}/README.md" "${bundle_dir}/README.md"
fi

# Checksums use relative names from inside the bundle.
( cd "${bundle_dir}" && sha256sum proxy-vmconnect-logon-plugin.so manifest.env > SHA256SUMS )

rm -f "${tarball_path}"
tar -C "${out_dir}" \
	--sort=name --owner=0 --group=0 --numeric-owner \
	-czf "${tarball_path}" vmconnect-module

echo "== Bundle contents =="
( cd "${out_dir}" && find vmconnect-module -maxdepth 1 -type f -printf '%M %s %p\n' | sort )
echo "== Bundle SHA256SUMS =="
cat "${bundle_dir}/SHA256SUMS"
echo "== Tarball =="
ls -l "${tarball_path}"
tar -tzf "${tarball_path}"
sha256sum "${tarball_path}"
