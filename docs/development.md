# Development

## Code layout

| Path | Purpose |
| --- | --- |
| `src/vmconnect-logon.c` | Module implementation: proxy hooks, logging, Save Session Info call, version gate use. |
| `src/vmconnect-state.h` | Per-session state helpers: arm, single attempt, retry on failure, rate limit. |
| `src/vmconnect-version.h` | FreeRDP version parsing and major.minor compatibility check. |
| `build/ci-entrypoint.sh` | Container entrypoint: installs Ubuntu 26.10 packages, builds, tests, and packages the bundle. |
| `build/build-in-container.sh` | Compiles the module, generates `out/manifest.env`, and runs the unit, smoke, and installer tests. |
| `build/package-bundle.sh` | Stages `out/vmconnect-module/` and creates `out/vmconnect-logon-module.tar.gz`. |
| `deploy/install.sh` | Bundle installer, copied into `vmconnect-module/` for release artifacts. |
| `deploy/update-from-channel.sh` | Client updater for release channels. |
| `deploy/verify.sh` | Read-only status report for proxy, module, configuration, service, and logs. |
| `scripts/channel_tool.py` | Channel manifest validation, candidate handling, promotion, and build resolution. |
| `schemas/channel.schema.json` | JSON schema for `channels/*.json`. |
| `tests/` | Unit tests, smoke load test, and installer policy tests. |
| `.github/workflows/` | `build.yml` and `promote.yml`. |

## Build in the Ubuntu 26.10 container

CI builds the module inside an `ubuntu:26.10` container so the compiler and FreeRDP 3 headers match the target `freerdp-proxy` package. Run the same flow locally from the repository root:

```bash
docker run --rm -v "$PWD:/work" -w /work ubuntu:26.10 \
  bash build/ci-entrypoint.sh
```

The entrypoint installs the required Ubuntu packages (`freerdp-proxy`, `freerdp3-dev`, `gcc`, `libc6-dev`, `binutils`, `file`, `pkg-config`, `python3`, `openssl`, `iproute2`), then runs `build/build-in-container.sh`, `build/package-bundle.sh`, the channel tool tests, and manifest validation. Behind an HTTP proxy, pass the standard proxy environment variables to the container (`http_proxy`, `https_proxy`, `no_proxy`, and their uppercase forms).

`build/build-in-container.sh` compiles all `src/*.c` files into `out/proxy-vmconnect-logon-plugin.so`, reads the FreeRDP version from the compiled headers to write `out/manifest.env`, and runs the unit state test, smoke load test, and installer policy test. It checks that the plugin:

- imports only libc and pthread symbols, with no WinPR or FreeRDP dynamic imports;
- exports `proxy_module_entry_point` and hides internal symbols;
- links only the expected runtime libraries.

The build fails when the header version and `freerdp-proxy --version` disagree, so headers and proxy must come from the same Ubuntu package set. For local prototyping only, `--allow-missing-tests` skips missing test files with a warning; CI does not pass it.

Outputs in `out/`:

| Path | Contents |
| --- | --- |
| `proxy-vmconnect-logon-plugin.so` | Compiled module. |
| `manifest.env` | Version metadata generated from the compiled FreeRDP headers. |
| `vmconnect-module/` | Staged release bundle. |
| `vmconnect-logon-module.tar.gz` | Release archive with top-level directory `vmconnect-module/`. |
| `ci-metadata.env` | Package version and build metadata for the workflow. |

## Tests

The state helper test compiles on its own without FreeRDP headers:

```bash
gcc -std=gnu11 -D_GNU_SOURCE -O2 -Wall -Wextra -Werror \
  -Isrc -o /tmp/test-vmconnect-state tests/unit-state-test.c
/tmp/test-vmconnect-state
```

Channel tool tests use the Python standard library:

```bash
python3 -m unittest discover -s tests -p 'test_*.py'
```

The state test, smoke test, and installer policy test also run inside `build/build-in-container.sh`.

The smoke test loads the plugin with the stock `/usr/bin/freerdp-proxy` in a temporary working directory on high TCP ports. It does not need root and does not touch system configuration, vsock, `/opt/hv-proxy`, or the running service. It checks the proxy log for module load, registration, and unload lines.

```bash
bash tests/smoke-load.sh
```

Installer policy tests build temporary bundles and fake proxy binaries and exercise the installer through its test hooks. They must run as root inside the test container and use only temporary directories:

```bash
bash tests/installer-policy.sh
```

Check a real bundle against the installed proxy without changing anything:

```bash
bash vmconnect-module/install.sh --check-only
```

CI runs the unit tests, smoke test, installer policy tests, channel tool tests, and manifest validation. CI cannot prove that VMConnect resizes; run the canary check in [client-updates.md](client-updates.md#canary-procedure) before promotion.

## Module API pin and ABI caveat

The module is compiled against the public proxy module API of FreeRDP 3.33.1. It includes only public headers for the proxy module manager, proxy context, FreeRDP context, and session types. It does not import FreeRDP or WinPR symbols; the shared object depends on libc and pthread only, and resolves `freerdp_get_version_string` dynamically for the runtime gate.

The loader still expects the module's entry point and plugin structure layout to match the running proxy. For that reason the module carries a runtime gate: it compares the running FreeRDP major.minor from `freerdp_get_version_string()` with the compile-time headers and refuses registration on a mismatch before touching proxy structures.

The header pin, the bundle `manifest.env`, and the runtime gate work together:

- Patch releases within the same major.minor are treated as compatible when `ALLOW_SAME_MINOR=1`.
- A different FreeRDP minor is not compatible. Rebuild the module against the matching Ubuntu packages, update `manifest.env`, regenerate `SHA256SUMS`, and rerun the tests.
- The runtime gate covers unattended proxy upgrades between installer runs. The stock proxy keeps working without the plugin if the gate refuses it.

## File contracts

### Bundle layout

`build/package-bundle.sh` stages `out/vmconnect-module/` and packs `vmconnect-logon-module.tar.gz` with one top-level directory:

```text
vmconnect-module/
  proxy-vmconnect-logon-plugin.so
  manifest.env
  SHA256SUMS
  install.sh
  smoke-test.sh
  README.md
```

The client updater requires `proxy-vmconnect-logon-plugin.so`, `manifest.env`, `SHA256SUMS`, `install.sh`, and `smoke-test.sh`. It rejects archives with absolute paths, parent-directory entries, or symlinks for the plugin and scripts.

### `manifest.env`

`build/build-in-container.sh` generates this file from the compiled FreeRDP headers, with `ALLOW_SAME_MINOR=1`. The installer parses it as data, never sources it, and accepts comment lines starting with `#` and strict `KEY=VALUE` lines with no whitespace or CR characters.

```text
BUILT_VERSION=3.33.1
ABI_SERIES=3.33
ALLOW_SAME_MINOR=1
```

| Key | Rules |
| --- | --- |
| `BUILT_VERSION` | Required. FreeRDP version the module was built against, as `x.y.z`. |
| `ABI_SERIES` | Required. `x.y` and must equal `major.minor` of `BUILT_VERSION`. |
| `ALLOW_SAME_MINOR` | Optional. `0` or `1`; defaults to `0` when absent. `1` accepts another patch release in `ABI_SERIES` and prints a rebuild recommendation. |

Unknown keys and malformed lines cause the installer to stop.

### `SHA256SUMS`

The installer verifies `SHA256SUMS` before it parses `manifest.env` or installs anything. `build/package-bundle.sh` generates it from the bundle directory:

```bash
cd out/vmconnect-module
sha256sum proxy-vmconnect-logon-plugin.so manifest.env > SHA256SUMS
```

## Changing the FreeRDP target

When the target Ubuntu `freerdp-proxy` moves to a new FreeRDP minor:

1. Update the container package set so `freerdp-proxy` and `freerdp3-dev` come from the matching Ubuntu release.
2. Run the container build again. It regenerates `out/manifest.env` from the new headers and checks the symbol and library rules.
3. Run `build/package-bundle.sh` to regenerate the bundle and `SHA256SUMS`.
4. Run the state test, smoke load test, installer policy tests, and `out/vmconnect-module/install.sh --check-only` against the target proxy.
5. Push the change so `build.yml` publishes a new immutable candidate build for the new package and ABI series. Do not reuse an existing build id or tag.

## Local checks before pushing

- State helper tests pass.
- Channel tool tests pass.
- Shell scripts are syntax-checked:

  ```bash
  bash -n build/*.sh deploy/*.sh tests/*.sh
  ```

- `channels/candidate.json` and `channels/stable.json` validate:

  ```bash
  python3 scripts/channel_tool.py validate --manifest channels/candidate.json
  python3 scripts/channel_tool.py validate --manifest channels/stable.json
  ```
