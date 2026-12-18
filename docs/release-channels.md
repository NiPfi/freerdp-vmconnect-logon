# Release channels

Every CI build is immutable and tied to the Ubuntu `freerdp-proxy` package and upstream FreeRDP version it was built with. Release channels are JSON pointers to those builds. A build is published once, then promoted or skipped by changing a channel file; promotion never rebuilds the module.

## Workflows

### `build.yml`

`build.yml` runs on pull requests, pushes, a schedule, and `workflow_dispatch`. It builds the module in an `ubuntu:26.10` container, runs unit tests, the smoke test, and installer policy tests, then:

- publishes release assets tagged with a build id, including `vmconnect-logon-module.tar.gz`;
- appends the build record to `channels/candidate.json`;
- skips the release when `channels/candidate.json` already contains a record for the same package and source commit.

A manual `workflow_dispatch` run accepts a `force_release` input to publish a new candidate even when a record for the same package and commit already exists.

### `promote.yml`

`promote.yml` runs on `workflow_dispatch` with inputs `build_id` and `notes` and uses the GitHub environment `stable`. It copies the exact candidate record for `build_id` into `channels/stable.json` and records the promotion metadata. It does not rebuild the module.

Promotion and rollback both work by moving the channel pointer. To roll back, promote a previous candidate build id.

CI cannot prove that VMConnect resizes. Test the build on the canary VM before promotion; see [client-updates.md](client-updates.md#canary-procedure).

## Channel files

Both channel files follow schema version 1 defined in `schemas/channel.schema.json`. Files live at:

```text
channels/candidate.json
channels/stable.json
```

Raw URLs:

```text
https://raw.githubusercontent.com/NiPfi/freerdp-vmconnect-logon/main/channels/stable.json
https://raw.githubusercontent.com/NiPfi/freerdp-vmconnect-logon/main/channels/candidate.json
```

### Top-level fields

| Field | Type | Meaning |
| --- | --- | --- |
| `schema` | integer | Schema version. Currently `1`. |
| `channel` | string | `candidate` or `stable`. |
| `updated_at` | string | UTC timestamp of the last channel file change. |
| `builds` | array | Build records defined below. |

### Build record

| Field | Type | Meaning |
| --- | --- | --- |
| `build_id` | string | Identifier assigned by `build.yml`. Used as the release tag and to pin a build on clients. |
| `tag` | string | Git and release tag for the build. |
| `freerdp_version` | string | Upstream FreeRDP version the module was compiled against, as `major.minor.patch`. |
| `freerdp_package` | string | Version of the Ubuntu `freerdp-proxy` package the module was built with. |
| `abi_series` | string | FreeRDP `major.minor` ABI series, for example `3.33`. |
| `allow_same_minor` | boolean | Whether clients may use this build with a different patch release in the same `abi_series`. |
| `artifact_url` | string | HTTPS URL of the release asset `vmconnect-logon-module.tar.gz`. |
| `sha256` | string | SHA-256 of the release asset. |
| `built_at` | string | UTC timestamp when CI built the artifact. |
| `source_commit` | string | Git commit the artifact was built from. |
| `run_url` | string | HTTPS URL of the workflow run that produced the build. |
| `promoted_at` | string or null | UTC timestamp of promotion to `stable`; null in `candidate`. |
| `promoted_by` | string or null | GitHub actor that promoted the build; null in `candidate`. |
| `notes` | string | Release or promotion notes. |

## Candidate and stable semantics

`candidate` holds builds produced by CI, including several FreeRDP versions and package versions. It is the source for promotion and for the canary VM.

`stable` holds promoted builds for default and shared VMs. It keeps one record per `(freerdp_package, abi_series)` pair, so several FreeRDP series can be served at the same time. Promoting a build replaces the record for its `(freerdp_package, abi_series)` pair only.

A stable record is a copy of the candidate record with the same `build_id`, `tag`, `artifact_url`, and `sha256`. The artifact is never replaced under an existing build id.

## Client resolution

The client reads `freerdp_version` from `freerdp-proxy --version` and the installed package version from `dpkg-query`, then asks `scripts/channel_tool.py` to resolve a build:

1. Within the local ABI series (major.minor of the installed FreeRDP version), a build with an exact `freerdp_package` match wins. The newest `built_at` wins among matches.
2. If no exact package match exists, builds in the same `abi_series` are eligible when their record sets `allow_same_minor` to true. The newest `built_at` wins among those.
3. Builds in another ABI series are never selected.
4. A pinned build id is considered alone, under the same compatibility check. It is not installed when it fails that check.

When no compatible build exists, the updater exits without changes. See [client-updates.md](client-updates.md) for the client side.

## Promotion and rollback

Promote a tested candidate:

```text
Actions -> promote.yml -> Run workflow
  build_id: <candidate build id>
  notes: <why this build is promoted>
```

The workflow copies the candidate record into `channels/stable.json` and commits the channel file. No artifact is rebuilt or re-uploaded, so the SHA-256 stays identical.

To roll back, run `promote.yml` with the build id of an earlier compatible candidate build. The stable pointer moves back to the earlier immutable artifact. A stable build remains in `candidate` history, which is what makes this rollback possible.

Rollback on a single machine is separate from channel rollback: restore the previous module or remove the `[Plugins]` section as described in [client-updates.md](client-updates.md#rollback-to-stock).

## Multiple FreeRDP versions

Ubuntu package updates can move FreeRDP to a new patch release or a new minor series. Each build record names the exact `freerdp_package` and `abi_series` it was built with, and `stable` can hold one record per `(freerdp_package, abi_series)` pair.

Clients on an older package keep selecting the record for their package. Clients that receive a newer package select a matching record if one exists. When the FreeRDP minor changes, a new build against the new ABI series is required; builds from the old series are never selected for it.

## Rebuilding for a new FreeRDP version

The module is built against FreeRDP 3.33.1. A different FreeRDP minor needs a rebuild against the matching Ubuntu packages:

1. Update the build container package set so `freerdp-proxy` and `freerdp3-dev` come from the target Ubuntu release.
2. Run the container build. It compiles against the new headers, checks that the header version matches `freerdp-proxy --version`, and writes `out/manifest.env` with the new `BUILT_VERSION` and `ABI_SERIES`.
3. Run the bundle packager and the unit, smoke, and installer policy tests. `SHA256SUMS` is regenerated from the new plugin and manifest.
4. Commit and push. `build.yml` publishes a new candidate build tied to the new package and ABI series.
5. Test on the canary VM, then promote.

Do not edit existing build records or re-upload artifacts under an existing tag. See [development.md](development.md#changing-the-freerdp-target) for the build commands and [development.md](development.md#file-contracts) for the bundle files.

## Required GitHub settings

Repository administrators need to configure the following:

- Enable GitHub Actions.
- Give the workflow `GITHUB_TOKEN` permission to write contents, so `build.yml` can publish releases and commit channel JSON.
- Create the environment `stable` with required reviewers, so promotion needs approval.
- Protect `main` if direct pushes to channel files should be restricted.
- Keep the repository public for unauthenticated raw channel and release downloads, or provide a mirror or credentials for clients that cannot use public URLs.

The workflows use the official `actions/checkout` and `actions/upload-artifact` actions.
