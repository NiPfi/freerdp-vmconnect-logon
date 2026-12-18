# freerdp-vmconnect-logon

Out-of-tree FreeRDP proxy module that makes Hyper-V VMConnect Enhanced Session windows resizable when the remote desktop is GNOME Remote Desktop (GRD).

VMConnect only makes its Enhanced Session window resizable after its RDP ActiveX control raises `OnLoginComplete`. A Windows RDP server triggers that callback with a Save Session Info logon notification (`INFOTYPE_LOGON`, `INFOTYPE_LOGON_LONG`, or `INFOTYPE_LOGON_PLAINNOTIFY`). GRD never sends one, so the VMConnect window stays fixed-size even though GRD supports MS-RDPEDISP/DisplayControl resizing.

The `vmconnect-logon` module runs inside the stock Ubuntu `/usr/bin/freerdp-proxy`. It waits for the first mouse or keyboard input after the target connection is established, then sends a logon notification to the front connection. VMConnect raises `OnLoginComplete` and becomes resizable, and GRD's DisplayControl channel handles the resize. No patched FreeRDP libraries are needed.

## Status

The repository is public. The module was verified on Ubuntu 26.10 with GNOME 51, GRD 51, and FreeRDP 3.33.1: resizing VMConnect after the first input changed the Mutter virtual monitor to `2204x1113`. The first GitHub Actions run built and tested the module and published a candidate in `channels/candidate.json`; no build has been promoted to `stable` yet.

The verified test covers one interactive login. Resize on the GDM greeter and long reconnect cycles are not yet covered.

## How it works

- The stock proxy loads the module when `proxy.ini` contains:
  ```ini
  [Plugins]
  Modules=vmconnect-logon
  ```
- The `ClientPostConnect` hook arms state for the session once the target connection is up.
- On the first mouse or keyboard event from the front, the input filter sends `SaveSessionInfo(front, INFO_TYPE_LOGON_LONG, ...)` on the front input/server path. Input is always proxied. If sending fails, the next input retries.
- Per-session state is removed on disconnect and session end.
- The module logs to stderr with a `[vmconnect-logon]` prefix and uses only libc and pthread at runtime.

See [docs/architecture.md](docs/architecture.md) for the sequence and hook details.

## Repository layout

| Path | Contents |
| --- | --- |
| `src/` | Module source |
| `build/` | Container build entrypoint, compile script, and bundle packager |
| `out/` | Build output: the plugin, `manifest.env`, `vmconnect-module/`, and `vmconnect-logon-module.tar.gz` (ignored by git) |
| `deploy/install.sh` | Source for the bundle installer |
| `deploy/update-from-channel.sh` | Client updater for release channels |
| `deploy/verify.sh` | Read-only status report |
| `scripts/channel_tool.py` | Channel manifest validation and build resolution |
| `channels/` | `candidate.json` and `stable.json` channel pointers |
| `tests/` | Unit, smoke, and installer policy tests |
| `.github/workflows/` | `build.yml` and `promote.yml` |
| `docs/` | Architecture, release channels, client updates, development |

The release bundle contains `proxy-vmconnect-logon-plugin.so`, `manifest.env`, `SHA256SUMS`, `install.sh`, `smoke-test.sh`, and `README.md` under a top-level `vmconnect-module/` directory.

## Install from the bundle

Extract the release tarball, or use `out/vmconnect-module/` after a local build. Run the installer as root on the guest. It checks `SHA256SUMS` and the FreeRDP version, then installs `proxy-vmconnect-logon-plugin.so` to `/usr/lib/x86_64-linux-gnu/freerdp3/proxy/`.

```bash
cd vmconnect-module
sudo bash install.sh
```

Check compatibility without writing anything:

```bash
bash install.sh --check-only
```

Add the plugin section to `proxy.ini` and restart the proxy service. The installer does not edit `proxy.ini`.

```ini
[Plugins]
Modules=vmconnect-logon
```

```bash
sudo systemctl restart hv-proxy
```

Pass `--restart-hv-proxy` to `install.sh` to restart an existing `hv-proxy.service` after installation:

```bash
sudo bash install.sh --restart-hv-proxy
```

Test the bundle without changing system files or the service:

```bash
bash smoke-test.sh
```

## Update from a channel

The updater fetches the channel file, resolves a compatible build, verifies its SHA-256, runs the bundle smoke test and installer, and restarts `hv-proxy` on success. It expects the `[Plugins]` section to exist already and needs root for the install step. Run it from a repository checkout so `scripts/channel_tool.py` is available.

```bash
sudo bash deploy/update-from-channel.sh --channel stable
```

Check the selection without installing. `--dry-run` does not need root:

```bash
bash deploy/update-from-channel.sh --channel stable --dry-run
```

Use `--channel candidate` for the canary VM and `--pin <build-id>` to pin a specific build. `--no-restart` skips the service restart, and `--manifest-url` overrides the channel URL for a mirror. See [docs/client-updates.md](docs/client-updates.md) for the full flow.

## Release channels

- `candidate` receives each published immutable CI build, tagged with a build id.
- `stable` receives a copy of an exact candidate record after promotion. Promotion does not rebuild anything.
- The client resolves an exact `freerdp_package` match first, then a same `abi_series` build when the record sets `allow_same_minor`.

Channel URLs:

```text
https://raw.githubusercontent.com/NiPfi/freerdp-vmconnect-logon/main/channels/stable.json
https://raw.githubusercontent.com/NiPfi/freerdp-vmconnect-logon/main/channels/candidate.json
```

See [docs/release-channels.md](docs/release-channels.md) for the record format, promotion, rollback, and required GitHub settings.

## Verification

From a repository checkout after a build:

```bash
bash tests/smoke-load.sh
bash deploy/verify.sh
```

The bundle smoke test does the same check as `tests/smoke-load.sh` against the bundled plugin:

```bash
bash smoke-test.sh
```

The smoke test loads the plugin into the stock proxy in a temporary working directory on high TCP ports. It does not touch the system configuration or the running service. `verify.sh` is read-only and reports the proxy, module file, `proxy.ini` plugin entry, service state, and journal evidence.

For the end-to-end check, connect with VMConnect Enhanced Session, log in, send one mouse or keyboard input, resize the window, and confirm that the virtual monitor size reported by Mutter changes. Check the proxy logs for the armed state and the synthetic Save Session Info message:

```bash
journalctl -u hv-proxy
```

CI cannot prove that VMConnect resizes. Run this check on the canary VM before promoting a build to `stable`.

## Limitations

- Resize becomes available after the first input following the target connection, not at activation.
- GDM greeter resize and long reconnect cycles are not covered by the verified test.
- The module is built against FreeRDP 3.33.1. The installer accepts that exact version, or a different patch release in the same major.minor series when `ALLOW_SAME_MINOR=1`. Other minor versions require a rebuild against the matching Ubuntu packages.
- After an unattended FreeRDP upgrade, the runtime version gate refuses to register the module if the proxy major.minor no longer matches. The stock proxy keeps running, but VMConnect stays fixed-size until a compatible build is installed.
- The updater never edits `proxy.ini`.
- The GitHub repository must be public for unauthenticated channel and release downloads, or a mirror with credentials is needed.

## License

Apache-2.0. See [LICENSE](LICENSE).
