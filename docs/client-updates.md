# Client updates

`deploy/update-from-channel.sh` updates a guest from a release channel. It fetches the channel file, resolves a compatible build, verifies the artifact, runs the bundle smoke test and installer, and restarts `hv-proxy` only on success.

The updater never edits `proxy.ini`. The `[Plugins]` section must already exist in the proxy configuration.

## Prerequisites

- A repository checkout, so `scripts/channel_tool.py` is available next to the updater in the repository layout.
- Root for the install step.
- Network access to the channel raw URL and the release asset URL, or a mirror.
- An existing `[Plugins]` section in `proxy.ini`:

  ```ini
  [Plugins]
  Modules=vmconnect-logon
  ```

## Channel selection

| Channel | Use |
| --- | --- |
| `stable` | Default and shared VMs. |
| `candidate` | Canary VM. Receives every CI build. |

Commands:

```bash
# Update from stable
sudo bash deploy/update-from-channel.sh --channel stable

# Update from candidate
sudo bash deploy/update-from-channel.sh --channel candidate

# Pin a specific build id
sudo bash deploy/update-from-channel.sh --channel candidate --pin <build-id>

# Show the selection without downloading or installing
bash deploy/update-from-channel.sh --channel stable --dry-run
```

Other options: `--no-restart` skips the `hv-proxy` restart, and `--manifest-url URL` reads the channel file from a mirror instead of the default raw GitHub URL.

The updater accepts the exact `freerdp_package` installed on the guest, or a build in the same `abi_series` when the record sets `allow_same_minor` to true. The newest `built_at` wins within each case. It never selects a build from another ABI series. A pinned `--pin` build id is used only when that build is compatible with the installed package.

When no compatible build exists, the updater makes no changes and exits cleanly. This is the expected result after a FreeRDP minor upgrade until a build for the new series is published.

## Updater flow

1. Read the installed FreeRDP version from `freerdp-proxy --version` and the installed package version from `dpkg-query` (`freerdp-proxy`, or `freerdp3-proxy` as fallback).
2. Fetch the channel manifest and validate it with `scripts/channel_tool.py`. The manifest `channel` field must match the requested channel.
3. Resolve a build for the installed FreeRDP version and package. An optional `--pin` build id is applied here.
4. Download `vmconnect-logon-module.tar.gz` from `artifact_url`.
5. Verify the downloaded file against the record `sha256`, then check the archive for unsafe paths before extraction.
6. Extract the bundle and run `smoke-test.sh`.
7. Run the bundle `install.sh`.
8. Restart `hv-proxy` unless `--no-restart` is set.

`--dry-run` stops after step 3 and prints the selected build, artifact URL, and checksum without changing anything. Any failure before step 8 leaves the installed module and the running service unchanged. Exit status is 0 on success or when no compatible build exists, 1 on an operational failure, and 2 on a usage error.

## Canary procedure

CI cannot prove that VMConnect resizes. Test a new candidate on the canary VM before promoting it to `stable`:

1. On the canary VM, update from the candidate channel:

   ```bash
   sudo bash deploy/update-from-channel.sh --channel candidate
   ```

2. Connect with VMConnect Enhanced Session and log in.
3. Move the mouse, click, or type once to trigger the module.
4. Resize the VMConnect window.
5. Confirm that the virtual monitor size reported by Mutter changes. The verified test on Ubuntu 26.10 with GNOME 51 and GRD 51 changed it to `2204x1113`.
6. Check the proxy logs and confirm the armed state and the synthetic Save Session Info message:

   ```bash
   journalctl -u hv-proxy | grep -E "vmconnect-logon|Successfully loaded proxy module"
   ```

7. If the check passes, promote that build id through `promote.yml`. See [release-channels.md](release-channels.md#promotion-and-rollback).

## Logs and verification

The stock proxy logs module registration at startup:

```text
Successfully loaded proxy module 'vmconnect-logon'
```

The module logs its own events to stderr with the `[vmconnect-logon]` prefix. Expected lines for a working session include:

```text
[vmconnect-logon] registered (built for FreeRDP ...)
[vmconnect-logon] target connected; logon notification armed (session=...)
[vmconnect-logon] synthetic SaveSessionInfo sent (type=LOGON_LONG, session=...)
[vmconnect-logon] session state cleared (hook=..., session=...)
```

A failed send logs `SaveSessionInfo failed #N (...); will retry on next input`. A refusal by the version gate logs `refusing to register: built for FreeRDP ...`.

`deploy/verify.sh` is read-only and can run without root. It reports the proxy version, installed module file and checksum, `[Plugins]` entry in `proxy.ini`, service properties, and matching journal lines:

```bash
bash deploy/verify.sh
```

## Rollback to stock

To keep Enhanced Session working without resize support, stop loading the module:

1. Remove the `[Plugins]` section from `proxy.ini`, or restore the previous `proxy.ini` backup.
2. Restart the service:

   ```bash
   sudo systemctl restart hv-proxy
   ```

3. Confirm that `journalctl -u hv-proxy` no longer reports the module as loaded and that Enhanced Session still connects.

Removing the `[Plugins]` section is enough. The installed `.so` file is ignored when it is not listed in `Modules`. The runtime version gate also covers unattended FreeRDP upgrades by refusing registration on a major.minor mismatch while the stock proxy keeps running.

The updater does not perform this rollback and never modifies `proxy.ini`.
