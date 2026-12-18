#!/usr/bin/env python3
"""Manage candidate/stable release channel manifests for the vmconnect-logon module.

Subcommands:
  validate        Validate a channel manifest.
  add-candidate   Validate/normalize a build record and add/replace it in candidate.json.
  has-candidate   Exit 0 iff a record with a given freerdp_package and source_commit exists.
  promote         Copy a candidate build record into stable.json (replacing same package+ABI).
  resolve         Select the best compatible build record for the local FreeRDP/package.

Selection policy (resolve):
  1. Exact freerdp_package match within the local ABI series (major.minor of
     freerdp_version) wins; newest built_at among matches.
  2. Otherwise, if no exact package match exists, builds from the same ABI series
     are eligible only when their record sets allow_same_minor=true; newest built_at wins.
  3. Builds from another ABI series are never selected.
  4. With --build-id, only that exact record is considered, under the same policy.

The manifest is validated against schemas/channel.schema.json semantics (implemented
with the Python standard library). Errors go to stderr and exit with status 2.
Exit status 1 means "not found / no compatible build".
"""

from __future__ import annotations

import argparse
import copy
import json
import os
import re
import stat
import sys
import tempfile
from datetime import datetime, timezone
from typing import Any
from urllib.parse import urlsplit

SCHEMA_VERSION = 1
CHANNELS = ("candidate", "stable")

CANONICAL_FIELDS = (
    "build_id",
    "tag",
    "freerdp_version",
    "freerdp_package",
    "abi_series",
    "allow_same_minor",
    "artifact_url",
    "sha256",
    "built_at",
    "source_commit",
    "run_url",
    "promoted_at",
    "promoted_by",
    "notes",
)

# Fields that every stored build record must carry.
MANIFEST_RECORD_FIELDS = CANONICAL_FIELDS

# Fields an incoming record for add-candidate must carry; promoted_* and notes are
# normalized to null/null/"" when absent.
INPUT_REQUIRED_FIELDS = (
    "build_id",
    "tag",
    "freerdp_version",
    "freerdp_package",
    "abi_series",
    "allow_same_minor",
    "artifact_url",
    "sha256",
    "built_at",
    "source_commit",
    "run_url",
)

MANIFEST_FIELDS = ("schema", "channel", "updated_at", "builds")

TIMESTAMP_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}(?:[0-9a-f]{24})?$")
VERSION_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
ABI_RE = re.compile(r"^(\d+)\.(\d+)$")


class ChannelError(Exception):
    """Validation or operational error (exit status 2)."""


def now_utc() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _validate_timestamp(field: str, value: Any) -> None:
    if not isinstance(value, str) or not TIMESTAMP_RE.match(value):
        raise ChannelError(
            f"{field}: must be a UTC timestamp formatted YYYY-MM-DDTHH:MM:SSZ"
        )
    try:
        datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError as exc:
        raise ChannelError(f"{field}: invalid timestamp {value!r}: {exc}") from None


def _require_nonempty_str(field: str, value: Any) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ChannelError(f"{field}: must be a non-empty string")
    if value != value.strip():
        raise ChannelError(f"{field}: must not have leading or trailing whitespace")
    return value


def _validate_https_url(field: str, value: Any) -> str:
    value = _require_nonempty_str(field, value)
    if not value.startswith("https://"):
        raise ChannelError(f"{field}: must be an https:// URL")
    if any(ch.isspace() for ch in value):
        raise ChannelError(f"{field}: must not contain whitespace")
    parts = urlsplit(value)
    if parts.scheme != "https" or not parts.netloc:
        raise ChannelError(f"{field}: invalid https URL {value!r}")
    return value


def normalize_record(
    record: Any,
    *,
    where: str = "build",
    fill_defaults: bool = False,
) -> dict[str, Any]:
    """Validate a build record and return it with canonical key order/normalized values."""
    if not isinstance(record, dict):
        raise ChannelError(f"{where}: must be a JSON object")

    unknown = sorted(set(record) - set(CANONICAL_FIELDS))
    if unknown:
        raise ChannelError(f"{where}: unknown field(s): {', '.join(unknown)}")

    required = INPUT_REQUIRED_FIELDS if fill_defaults else MANIFEST_RECORD_FIELDS
    missing = [f for f in required if f not in record]
    if missing:
        raise ChannelError(f"{where}: missing required field(s): {', '.join(missing)}")

    build_id = _require_nonempty_str("build_id", record["build_id"])
    if any(ch.isspace() for ch in build_id):
        raise ChannelError("build_id: must not contain whitespace")
    where = f"{where} ({build_id})"

    tag = _require_nonempty_str("tag", record["tag"])

    freerdp_version = _require_nonempty_str("freerdp_version", record["freerdp_version"])
    version_match = VERSION_RE.match(freerdp_version)
    if not version_match:
        raise ChannelError(
            f"{where}: freerdp_version must be X.Y.Z, got {freerdp_version!r}"
        )
    expected_abi = f"{version_match.group(1)}.{version_match.group(2)}"

    freerdp_package = _require_nonempty_str("freerdp_package", record["freerdp_package"])
    if any(ch.isspace() for ch in freerdp_package):
        raise ChannelError(f"{where}: freerdp_package must not contain whitespace")

    abi_series = _require_nonempty_str("abi_series", record["abi_series"])
    if not ABI_RE.match(abi_series):
        raise ChannelError(f"{where}: abi_series must be X.Y, got {abi_series!r}")
    if abi_series != expected_abi:
        raise ChannelError(
            f"{where}: abi_series {abi_series!r} does not match "
            f"freerdp_version {freerdp_version!r} major.minor {expected_abi!r}"
        )

    allow_same_minor = record["allow_same_minor"]
    if not isinstance(allow_same_minor, bool):
        raise ChannelError(f"{where}: allow_same_minor must be a boolean")

    artifact_url = _validate_https_url("artifact_url", record["artifact_url"])

    sha256 = record["sha256"]
    if not isinstance(sha256, str) or not SHA256_RE.match(sha256.lower()):
        raise ChannelError(f"{where}: sha256 must be 64 hexadecimal characters")
    sha256 = sha256.lower()

    built_at = record["built_at"]
    _validate_timestamp(f"{where}: built_at", built_at)

    source_commit = record["source_commit"]
    if not isinstance(source_commit, str) or not COMMIT_RE.match(source_commit.lower()):
        raise ChannelError(
            f"{where}: source_commit must be a full 40- or 64-character hex SHA"
        )
    source_commit = source_commit.lower()

    run_url = _validate_https_url("run_url", record["run_url"])

    if fill_defaults:
        promoted_at = record.get("promoted_at")
        promoted_by = record.get("promoted_by")
        notes = record.get("notes", "")
    else:
        promoted_at = record["promoted_at"]
        promoted_by = record["promoted_by"]
        notes = record["notes"]

    if promoted_at is not None:
        _validate_timestamp(f"{where}: promoted_at", promoted_at)
    if promoted_by is not None:
        promoted_by = _require_nonempty_str("promoted_by", promoted_by)
    if not isinstance(notes, str):
        raise ChannelError(f"{where}: notes must be a string")

    normalized = {
        "build_id": build_id,
        "tag": tag,
        "freerdp_version": freerdp_version,
        "freerdp_package": freerdp_package,
        "abi_series": abi_series,
        "allow_same_minor": allow_same_minor,
        "artifact_url": artifact_url,
        "sha256": sha256,
        "built_at": built_at,
        "source_commit": source_commit,
        "run_url": run_url,
        "promoted_at": promoted_at,
        "promoted_by": promoted_by,
        "notes": notes,
    }
    return normalized


def normalize_manifest(
    data: Any,
    *,
    expected_channel: str | None = None,
    fill_record_defaults: bool = False,
) -> dict[str, Any]:
    """Validate a manifest object and return a normalized copy."""
    if not isinstance(data, dict):
        raise ChannelError("manifest: must be a JSON object")

    unknown = sorted(set(data) - set(MANIFEST_FIELDS))
    if unknown:
        raise ChannelError(f"manifest: unknown field(s): {', '.join(unknown)}")

    missing = [f for f in MANIFEST_FIELDS if f not in data]
    if missing:
        raise ChannelError(f"manifest: missing required field(s): {', '.join(missing)}")

    schema = data["schema"]
    if isinstance(schema, bool) or not isinstance(schema, int) or schema != SCHEMA_VERSION:
        raise ChannelError(f"manifest: schema must be {SCHEMA_VERSION}, got {schema!r}")

    channel = data["channel"]
    if not isinstance(channel, str) or channel not in CHANNELS:
        raise ChannelError(
            f"manifest: channel must be one of {', '.join(CHANNELS)}, got {channel!r}"
        )
    if expected_channel is not None and channel != expected_channel:
        raise ChannelError(
            f"manifest: expected channel {expected_channel!r}, got {channel!r}"
        )

    updated_at = data["updated_at"]
    _validate_timestamp("manifest: updated_at", updated_at)

    builds = data["builds"]
    if not isinstance(builds, list):
        raise ChannelError("manifest: builds must be an array")

    normalized_builds: list[dict[str, Any]] = []
    seen_build_ids: set[str] = set()
    seen_package_abi: set[tuple[str, str]] = set()
    for index, raw in enumerate(builds):
        record = normalize_record(
            raw,
            where=f"builds[{index}]",
            fill_defaults=fill_record_defaults,
        )
        build_id = record["build_id"]
        if build_id in seen_build_ids:
            raise ChannelError(
                f"manifest: duplicate build_id {build_id!r} in {channel} channel"
            )
        seen_build_ids.add(build_id)
        key = (record["freerdp_package"], record["abi_series"])
        if channel == "stable" and key in seen_package_abi:
            raise ChannelError(
                "manifest: duplicate stable record for freerdp_package="
                f"{key[0]!r} abi_series={key[1]!r} (build_id {build_id!r})"
            )
        seen_package_abi.add(key)
        normalized_builds.append(record)

    return {
        "schema": SCHEMA_VERSION,
        "channel": channel,
        "updated_at": updated_at,
        "builds": normalized_builds,
    }


def load_json_file(path: str, *, label: str) -> Any:
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except OSError as exc:
        raise ChannelError(f"{label} {path!r}: cannot read: {exc}") from None
    except UnicodeDecodeError as exc:
        raise ChannelError(f"{label} {path!r}: not valid UTF-8: {exc}") from None
    except json.JSONDecodeError as exc:
        raise ChannelError(f"{label} {path!r}: invalid JSON: {exc}") from None


def load_manifest(
    path: str,
    *,
    expected_channel: str | None = None,
    label: str = "manifest",
) -> dict[str, Any]:
    data = load_json_file(path, label=label)
    return normalize_manifest(data, expected_channel=expected_channel)


def write_manifest_atomic(path: str, manifest: dict[str, Any]) -> None:
    """Write a manifest as 2-space JSON with trailing LF atomically (temp + os.replace)."""
    normalized = normalize_manifest(
        manifest,
        expected_channel=manifest.get("channel") if isinstance(manifest, dict) else None,
    )
    text = json.dumps(normalized, indent=2, ensure_ascii=False) + "\n"
    directory = os.path.dirname(os.path.abspath(path)) or "."
    try:
        mode = stat.S_IMODE(os.stat(path).st_mode)
    except OSError:
        mode = 0o644
    fd, tmp_path = tempfile.mkstemp(prefix=".channel-manifest-", suffix=".tmp", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        try:
            os.chmod(tmp_path, mode)
        except OSError:
            pass
        os.replace(tmp_path, path)
    except BaseException:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def _record_sort_key(record: dict[str, Any]) -> tuple[str, str, str]:
    # Newest built_at wins; promoted_at then build_id break ties deterministically.
    return (record["built_at"], record.get("promoted_at") or "", record["build_id"])


def _is_compatible(record: dict[str, Any], freeerdp_package: str, abi_series: str) -> bool:
    if record["abi_series"] != abi_series:
        return False
    if record["freerdp_package"] == freeerdp_package:
        return True
    return record["allow_same_minor"] is True


def select_build(
    manifest: dict[str, Any],
    *,
    freeerdp_version: str,
    freeerdp_package: str,
    build_id: str | None = None,
) -> dict[str, Any] | None:
    version_match = VERSION_RE.match(freeerdp_version)
    if not version_match:
        raise ChannelError(f"freeerdp_version must be X.Y.Z, got {freeerdp_version!r}")
    abi_series = f"{version_match.group(1)}.{version_match.group(2)}"
    if not freeerdp_package.strip():
        raise ChannelError("freeerdp_package must be a non-empty string")

    builds = manifest["builds"]

    if build_id is not None:
        for record in builds:
            if record["build_id"] == build_id:
                if _is_compatible(record, freeerdp_package, abi_series):
                    return record
                return None
        return None

    same_abi = [r for r in builds if r["abi_series"] == abi_series]
    exact = [r for r in same_abi if r["freerdp_package"] == freeerdp_package]
    if exact:
        return max(exact, key=_record_sort_key)

    same_minor = [r for r in same_abi if r["allow_same_minor"] is True]
    if same_minor:
        return max(same_minor, key=_record_sort_key)

    return None


def cmd_validate(args: argparse.Namespace) -> int:
    manifest = load_manifest(args.manifest)
    print(f"OK: {manifest['channel']} manifest with {len(manifest['builds'])} build(s)")
    return 0


def cmd_add_candidate(args: argparse.Namespace) -> int:
    manifest = load_manifest(args.manifest, expected_channel="candidate")
    raw_record = load_json_file(args.record, label="record")
    record = normalize_record(raw_record, where="record", fill_defaults=True)
    # Candidate records are never promoted; stable copies carry promotion metadata.
    record["promoted_at"] = None
    record["promoted_by"] = None

    builds = manifest["builds"]
    replaced = False
    for index, existing in enumerate(builds):
        if existing["build_id"] == record["build_id"]:
            builds[index] = record
            replaced = True
            break
    if not replaced:
        builds.append(record)

    manifest["updated_at"] = now_utc()
    # Validate the final manifest (duplicates, etc.) before the atomic write.
    manifest = normalize_manifest(manifest, expected_channel="candidate")
    write_manifest_atomic(args.manifest, manifest)
    action = "replaced" if replaced else "added"
    print(f"{action} candidate build {record['build_id']} in {args.manifest}")
    return 0


def cmd_has_candidate(args: argparse.Namespace) -> int:
    manifest = load_manifest(args.manifest, expected_channel="candidate")
    package = args.freeerdp_package.strip()
    commit = args.source_commit.strip().lower()
    if not package:
        raise ChannelError("--freeerdp-package must not be empty")
    if not COMMIT_RE.match(commit):
        raise ChannelError("--source-commit must be a full 40- or 64-character hex SHA")
    for record in manifest["builds"]:
        if record["freerdp_package"] == package and record["source_commit"] == commit:
            return 0
    return 1


def cmd_promote(args: argparse.Namespace) -> int:
    candidate = load_manifest(
        args.candidate, expected_channel="candidate", label="candidate manifest"
    )
    stable = load_manifest(
        args.stable, expected_channel="stable", label="stable manifest"
    )
    actor = args.actor.strip()
    if not actor:
        raise ChannelError("--actor must not be empty")
    if args.notes is None:
        notes = ""
    elif not isinstance(args.notes, str):
        raise ChannelError("--notes must be a string")
    else:
        notes = args.notes

    source = None
    for record in candidate["builds"]:
        if record["build_id"] == args.build_id:
            source = record
            break
    if source is None:
        raise ChannelError(
            f"build_id {args.build_id!r} not found in candidate manifest {args.candidate!r}"
        )

    promoted = copy.deepcopy(source)
    promoted["promoted_at"] = now_utc()
    promoted["promoted_by"] = actor
    promoted["notes"] = notes

    key = (promoted["freerdp_package"], promoted["abi_series"])
    builds = stable["builds"]
    replaced = False
    for index, existing in enumerate(builds):
        if (existing["freerdp_package"], existing["abi_series"]) == key:
            builds[index] = promoted
            replaced = True
            break
    if not replaced:
        builds.append(promoted)

    stable["updated_at"] = now_utc()
    stable = normalize_manifest(stable, expected_channel="stable")
    write_manifest_atomic(args.stable, stable)
    action = "replaced" if replaced else "added"
    print(
        f"promoted {promoted['build_id']} to stable ({action} record for "
        f"{promoted['freerdp_package']} / ABI {promoted['abi_series']})"
    )
    return 0


def cmd_resolve(args: argparse.Namespace) -> int:
    manifest = load_manifest(args.manifest)
    record = select_build(
        manifest,
        freeerdp_version=args.freeerdp_version,
        freeerdp_package=args.freeerdp_package,
        build_id=args.build_id,
    )
    if record is None:
        detail = f"build_id={args.build_id!r}" if args.build_id is not None else (
            f"freeerdp_version={args.freeerdp_version!r} "
            f"freeerdp_package={args.freeerdp_package!r}"
        )
        print(
            f"no compatible build in {manifest['channel']} channel for {detail}",
            file=sys.stderr,
        )
        return 1
    sys.stdout.write(json.dumps(record, indent=2, ensure_ascii=False) + "\n")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Manage candidate/stable channel manifests for the vmconnect-logon module."
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_validate = sub.add_parser("validate", help="validate a channel manifest")
    p_validate.add_argument("--manifest", required=True)
    p_validate.set_defaults(func=cmd_validate)

    p_add = sub.add_parser("add-candidate", help="add or replace a candidate build record")
    p_add.add_argument("--manifest", required=True)
    p_add.add_argument("--record", required=True)
    p_add.set_defaults(func=cmd_add_candidate)

    p_has = sub.add_parser(
        "has-candidate", help="check whether a package + source_commit exists in candidate"
    )
    p_has.add_argument("--manifest", required=True)
    p_has.add_argument(
        "--freerdp-package", "--freeerdp-package", dest="freeerdp_package", required=True
    )
    p_has.add_argument("--source-commit", required=True)
    p_has.set_defaults(func=cmd_has_candidate)

    p_promote = sub.add_parser("promote", help="promote a candidate build to stable")
    p_promote.add_argument("--candidate", required=True)
    p_promote.add_argument("--stable", required=True)
    p_promote.add_argument("--build-id", required=True)
    p_promote.add_argument("--actor", required=True)
    p_promote.add_argument("--notes", default="")
    p_promote.set_defaults(func=cmd_promote)

    p_resolve = sub.add_parser("resolve", help="resolve the build for local FreeRDP")
    p_resolve.add_argument("--manifest", required=True)
    p_resolve.add_argument(
        "--freerdp-version", "--freeerdp-version", dest="freeerdp_version", required=True
    )
    p_resolve.add_argument(
        "--freerdp-package", "--freeerdp-package", dest="freeerdp_package", required=True
    )
    p_resolve.add_argument("--build-id", default=None)
    p_resolve.set_defaults(func=cmd_resolve)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except ChannelError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except Exception as exc:  # defensive: all errors must map to exit status 2
        print(f"error: unexpected failure: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
