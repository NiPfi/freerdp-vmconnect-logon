#!/usr/bin/env python3
"""Tests for scripts/channel_tool.py (Python 3 stdlib unittest, temp dirs only)."""

from __future__ import annotations

import copy
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
TOOL = REPO_ROOT / "scripts" / "channel_tool.py"
SCHEMA = REPO_ROOT / "schemas" / "channel.schema.json"
REPO_CANDIDATE = REPO_ROOT / "channels" / "candidate.json"
REPO_STABLE = REPO_ROOT / "channels" / "stable.json"

TS_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
SHA_A = "a" * 64
SHA_B = "b" * 64
SHA_C = "c" * 64
COMMIT_A = "1" * 40
COMMIT_B = "2" * 40
PKG_333 = "3.33.1+dfsg-0ubuntu0.26.10.1"
PKG_333_NEW = "3.33.2+dfsg-0ubuntu0.26.10.1"
PKG_334 = "3.34.0+dfsg-0ubuntu0.26.10.1"


def make_record(**overrides):
    record = {
        "build_id": "build-20261219T101500Z-12-abc1234",
        "tag": "build-20261219T101500Z-12-abc1234",
        "freerdp_version": "3.33.1",
        "freerdp_package": PKG_333,
        "abi_series": "3.33",
        "allow_same_minor": True,
        "artifact_url": (
            "https://github.com/NiPfi/freerdp-vmconnect-logon/releases/download/"
            "build-20261219T101500Z-12-abc1234/vmconnect-logon-module.tar.gz"
        ),
        "sha256": SHA_A,
        "built_at": "2026-12-19T10:15:00Z",
        "source_commit": COMMIT_A,
        "run_url": "https://github.com/NiPfi/freerdp-vmconnect-logon/actions/runs/123",
        "promoted_at": None,
        "promoted_by": None,
        "notes": "",
    }
    record.update(overrides)
    return record


def make_manifest(channel="candidate", builds=None, updated_at="2026-12-19T10:20:00Z"):
    return {
        "schema": 1,
        "channel": channel,
        "updated_at": updated_at,
        "builds": list(builds or []),
    }


def write_json(path: Path, data, newline="\n"):
    with open(path, "w", encoding="utf-8", newline=newline) as handle:
        json.dump(data, handle, indent=2)
        handle.write("\n")


class ToolTestCase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.candidate = self.tmp / "candidate.json"
        self.stable = self.tmp / "stable.json"
        write_json(self.candidate, make_manifest("candidate"))
        write_json(self.stable, make_manifest("stable"))

    def tearDown(self):
        self._tmp.cleanup()

    def run_cli(self, *args, cwd=None):
        return subprocess.run(
            [sys.executable, str(TOOL), *map(str, args)],
            capture_output=True,
            text=True,
            cwd=cwd or self.tmp,
            encoding="utf-8",
        )

    def read(self, path: Path):
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)

    def assert_ok(self, result):
        self.assertEqual(
            result.returncode,
            0,
            f"expected exit 0, got {result.returncode}\nstdout: {result.stdout}\nstderr: {result.stderr}",
        )

    def assert_fail(self, result, code=2):
        self.assertEqual(
            result.returncode,
            code,
            f"expected exit {code}, got {result.returncode}\nstdout: {result.stdout}\nstderr: {result.stderr}",
        )
        self.assertTrue(result.stderr.strip(), "expected an error message on stderr")

    def write_record_file(self, record, name="record.json") -> Path:
        path = self.tmp / name
        write_json(path, record)
        return path

    def add_candidate(self, record):
        record_path = self.write_record_file(
            record, name=f"rec-{record['build_id']}.json"
        )
        result = self.run_cli(
            "add-candidate", "--manifest", self.candidate, "--record", record_path
        )
        self.assert_ok(result)
        return result

    def write_manifest_file(self, name, data):
        path = self.tmp / name
        write_json(path, data)
        return path


class InitialRepoFilesTest(unittest.TestCase):
    def test_initial_manifests(self):
        for path, channel in (
            (REPO_CANDIDATE, "candidate"),
            (REPO_STABLE, "stable"),
        ):
            raw = path.read_bytes()
            self.assertNotIn(b"\r", raw)
            self.assertTrue(raw.endswith(b"\n"))
            self.assertFalse(raw.endswith(b"\n\n"))
            data = json.loads(raw.decode("utf-8"))
            self.assertEqual(
                raw.decode("utf-8"),
                json.dumps(data, indent=2, ensure_ascii=False) + "\n",
            )
            self.assertEqual(data["schema"], 1)
            self.assertEqual(data["channel"], channel)
            self.assertRegex(data["updated_at"], TS_RE)
            self.assertEqual(data["builds"], [])

    def test_schema_file_is_valid_json_with_expected_constraints(self):
        raw = SCHEMA.read_bytes()
        self.assertNotIn(b"\r", raw)
        schema = json.loads(raw.decode("utf-8"))
        self.assertIn("2020-12", schema["$schema"])
        self.assertEqual(schema["properties"]["schema"]["const"], 1)
        self.assertEqual(
            schema["properties"]["channel"]["enum"], ["candidate", "stable"]
        )
        build = schema["$defs"]["build"]
        self.assertEqual(
            set(build["required"]),
            {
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
            },
        )
        self.assertEqual(build["properties"]["sha256"]["pattern"], "^[0-9a-f]{64}$")
        self.assertTrue(build["properties"]["artifact_url"]["pattern"].startswith("^https://"))


class ValidateCommandTest(ToolTestCase):
    def test_valid_manifests(self):
        for manifest in (self.candidate, self.stable):
            result = self.run_cli("validate", "--manifest", manifest)
            self.assert_ok(result)
            self.assertIn("OK:", result.stdout)

    def test_validate_repo_manifests(self):
        for manifest in (REPO_CANDIDATE, REPO_STABLE):
            self.assert_ok(self.run_cli("validate", "--manifest", manifest))

    def test_missing_required_manifest_fields(self):
        data = make_manifest("candidate")
        del data["updated_at"]
        path = self.write_manifest_file("bad.json", data)
        self.assert_fail(self.run_cli("validate", "--manifest", path))

    def test_missing_required_record_fields(self):
        for field in (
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
        ):
            record = make_record()
            del record[field]
            path = self.write_manifest_file(
                f"missing-{field}.json", make_manifest("candidate", [record])
            )
            result = self.run_cli("validate", "--manifest", path)
            self.assert_fail(result)
            self.assertIn(field, result.stderr)

    def test_invalid_schema_version(self):
        for bad_schema in (2, 0, "1", True, None):
            data = make_manifest("candidate")
            data["schema"] = bad_schema
            path = self.write_manifest_file("bad-schema.json", data)
            result = self.run_cli("validate", "--manifest", path)
            self.assert_fail(result)
            self.assertIn("schema", result.stderr)

    def test_wrong_channel_name(self):
        data = make_manifest("beta")
        path = self.write_manifest_file("bad-channel.json", data)
        self.assert_fail(self.run_cli("validate", "--manifest", path))
        data = make_manifest("CANDIDATE")
        path = self.write_manifest_file("bad-channel2.json", data)
        self.assert_fail(self.run_cli("validate", "--manifest", path))

    def test_invalid_sha256(self):
        for bad in (
            "a" * 63,
            "a" * 65,
            "g" * 64,
            "",
            "sha256:" + "a" * 64,
            12345,
            None,
        ):
            record = make_record(sha256=bad)
            path = self.write_manifest_file(
                "bad-sha.json", make_manifest("candidate", [record])
            )
            result = self.run_cli("validate", "--manifest", path)
            self.assert_fail(result)
            self.assertIn("sha256", result.stderr)

    def test_non_https_artifact_url(self):
        for bad in (
            "http://github.com/x/vmconnect-logon-module.tar.gz",
            "file:///tmp/x.tar.gz",
            "https://",
            "github.com/x",
            "",
            None,
        ):
            record = make_record(artifact_url=bad)
            path = self.write_manifest_file(
                "bad-url.json", make_manifest("candidate", [record])
            )
            result = self.run_cli("validate", "--manifest", path)
            self.assert_fail(result)
            self.assertIn("artifact_url", result.stderr)

    def test_non_https_run_url(self):
        record = make_record(run_url="http://github.com/run")
        path = self.write_manifest_file(
            "bad-runurl.json", make_manifest("candidate", [record])
        )
        result = self.run_cli("validate", "--manifest", path)
        self.assert_fail(result)
        self.assertIn("run_url", result.stderr)

    def test_abi_series_mismatch(self):
        for version, abi in (
            ("3.33.1", "3.34"),
            ("3.33.1", "4.33"),
            ("3.33.1", "3"),
            ("3.33", "3.33"),
            ("3.33.1", "3.33.0"),
        ):
            record = make_record(freerdp_version=version, abi_series=abi)
            path = self.write_manifest_file(
                "bad-abi.json", make_manifest("candidate", [record])
            )
            result = self.run_cli("validate", "--manifest", path)
            self.assert_fail(result)

    def test_invalid_field_types_and_timestamps(self):
        cases = [
            {"allow_same_minor": "true"},
            {"allow_same_minor": 1},
            {"built_at": "2026-12-19 10:15:00"},
            {"built_at": "2026-02-30T10:15:00Z"},
            {"built_at": "2026-12-19T10:15:00+00:00"},
            {"promoted_at": "yesterday"},
            {"promoted_by": ""},
            {"notes": 42},
            {"source_commit": "abc1234"},
            {"source_commit": "z" * 40},
            {"build_id": ""},
            {"build_id": "has space"},
            {"freerdp_package": ""},
            {"unknown_extra": "x"},
        ]
        for index, overrides in enumerate(cases):
            record = make_record(**overrides)
            path = self.write_manifest_file(
                f"bad-field-{index}.json", make_manifest("candidate", [record])
            )
            result = self.run_cli("validate", "--manifest", path)
            self.assert_fail(result)

    def test_duplicate_build_id_in_candidate(self):
        record = make_record()
        manifest = make_manifest("candidate", [record, copy.deepcopy(record)])
        path = self.write_manifest_file("dup.json", manifest)
        result = self.run_cli("validate", "--manifest", path)
        self.assert_fail(result)
        self.assertIn("duplicate build_id", result.stderr)

    def test_duplicate_package_abi_in_stable(self):
        a = make_record(
            build_id="build-a",
            tag="build-a",
            promoted_at="2026-12-19T11:00:00Z",
            promoted_by="alice",
            notes="",
        )
        b = make_record(
            build_id="build-b",
            tag="build-b",
            sha256=SHA_B,
            source_commit=COMMIT_B,
            promoted_at="2026-12-19T12:00:00Z",
            promoted_by="bob",
            notes="",
        )
        path = self.write_manifest_file(
            "dup-stable.json", make_manifest("stable", [a, b])
        )
        result = self.run_cli("validate", "--manifest", path)
        self.assert_fail(result)
        self.assertIn("duplicate stable record", result.stderr)

    def test_same_package_abi_allowed_in_candidate(self):
        a = make_record(build_id="build-a", tag="build-a")
        b = make_record(build_id="build-b", tag="build-b", sha256=SHA_B)
        path = self.write_manifest_file(
            "many-candidates.json", make_manifest("candidate", [a, b])
        )
        self.assert_ok(self.run_cli("validate", "--manifest", path))

    def test_invalid_json_and_missing_file(self):
        bad = self.tmp / "bad.json"
        bad.write_text("{not json\n", encoding="utf-8")
        self.assert_fail(self.run_cli("validate", "--manifest", bad))
        self.assert_fail(self.run_cli("validate", "--manifest", self.tmp / "nope.json"))

    def test_validate_rejects_empty_abi_series_and_bad_version(self):
        record = make_record(freerdp_version="3.33")
        path = self.write_manifest_file(
            "badver.json", make_manifest("candidate", [record])
        )
        self.assert_fail(self.run_cli("validate", "--manifest", path))


class AddCandidateTest(ToolTestCase):
    def test_add_normalizes_and_updates_timestamp(self):
        raw_record = make_record(
            sha256=SHA_A.upper(),
            source_commit=COMMIT_A.upper(),
        )
        url = "https://github.com/NiPfi/freerdp-vmconnect-logon/releases/download/tag/vmconnect-logon-module.tar.gz"
        raw_record["artifact_url"] = url
        del raw_record["notes"]
        del raw_record["promoted_at"]
        del raw_record["promoted_by"]
        # promoted metadata in an incoming candidate record is normalized away
        raw_record["promoted_by"] = "someone"
        record_path = self.write_record_file(raw_record)
        before = self.read(self.candidate)["updated_at"]
        result = self.run_cli(
            "add-candidate", "--manifest", self.candidate, "--record", record_path
        )
        self.assert_ok(result)
        self.assertIn("added", result.stdout)
        data = self.read(self.candidate)
        self.assertEqual(len(data["builds"]), 1)
        record = data["builds"][0]
        self.assertEqual(record["sha256"], SHA_A)
        self.assertEqual(record["source_commit"], COMMIT_A)
        self.assertIsNone(record["promoted_at"])
        self.assertIsNone(record["promoted_by"])
        self.assertEqual(record["notes"], "")
        self.assertRegex(data["updated_at"], TS_RE)
        self.assertNotEqual(data["updated_at"], before)
        self.assertEqual(
            list(record.keys()),
            [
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
            ],
        )
        self.assert_ok(self.run_cli("validate", "--manifest", self.candidate))

    def test_add_appends_multiple_and_replaces_by_build_id(self):
        self.add_candidate(make_record(build_id="build-1", tag="build-1"))
        self.add_candidate(
            make_record(build_id="build-2", tag="build-2", sha256=SHA_B)
        )
        data = self.read(self.candidate)
        self.assertEqual([b["build_id"] for b in data["builds"]], ["build-1", "build-2"])

        replaced = make_record(
            build_id="build-1",
            tag="build-1",
            sha256=SHA_C,
            source_commit=COMMIT_B,
            notes="updated",
        )
        result = self.add_candidate(replaced)
        self.assertIn("replaced", result.stdout)
        data = self.read(self.candidate)
        self.assertEqual([b["build_id"] for b in data["builds"]], ["build-1", "build-2"])
        self.assertEqual(data["builds"][0]["sha256"], SHA_C)
        self.assertEqual(data["builds"][0]["source_commit"], COMMIT_B)
        self.assertEqual(data["builds"][1]["sha256"], SHA_B)
        self.assert_ok(self.run_cli("validate", "--manifest", self.candidate))

    def test_add_rejects_invalid_record_and_leaves_manifest_unchanged(self):
        original = self.candidate.read_bytes()
        bad = make_record(sha256="not-a-sha")
        record_path = self.write_record_file(bad)
        self.assert_fail(
            self.run_cli(
                "add-candidate", "--manifest", self.candidate, "--record", record_path
            )
        )
        self.assertEqual(self.candidate.read_bytes(), original)

    def test_add_rejects_stable_manifest_as_target(self):
        record_path = self.write_record_file(make_record())
        result = self.run_cli(
            "add-candidate", "--manifest", self.stable, "--record", record_path
        )
        self.assert_fail(result)
        self.assertEqual(self.read(self.stable)["builds"], [])

    def test_add_rejects_missing_required_record_field(self):
        record = make_record()
        del record["artifact_url"]
        record_path = self.write_record_file(record)
        self.assert_fail(
            self.run_cli(
                "add-candidate", "--manifest", self.candidate, "--record", record_path
            )
        )

    def test_add_error_exit_2_for_missing_record_file(self):
        result = self.run_cli(
            "add-candidate",
            "--manifest",
            self.candidate,
            "--record",
            self.tmp / "nope.json",
        )
        self.assert_fail(result, 2)


class HasCandidateTest(ToolTestCase):
    def test_match_and_non_match_exit_codes(self):
        self.add_candidate(make_record())
        result = self.run_cli(
            "has-candidate",
            "--manifest",
            self.candidate,
            "--freeerdp-package",
            PKG_333,
            "--source-commit",
            COMMIT_A,
        )
        self.assert_ok(result)
        result = self.run_cli(
            "has-candidate",
            "--manifest",
            self.candidate,
            "--freeerdp-package",
            PKG_333,
            "--source-commit",
            COMMIT_A.upper(),
        )
        self.assert_ok(result)
        result = self.run_cli(
            "has-candidate",
            "--manifest",
            self.candidate,
            "--freeerdp-package",
            PKG_333_NEW,
            "--source-commit",
            COMMIT_A,
        )
        self.assertEqual(result.returncode, 1)
        result = self.run_cli(
            "has-candidate",
            "--manifest",
            self.candidate,
            "--freeerdp-package",
            PKG_333,
            "--source-commit",
            COMMIT_B,
        )
        self.assertEqual(result.returncode, 1)

    def test_requires_both_values_on_same_record(self):
        self.add_candidate(make_record(build_id="build-1", source_commit=COMMIT_A))
        self.add_candidate(
            make_record(
                build_id="build-2",
                freerdp_package=PKG_333_NEW,
                freerdp_version="3.33.2",
                source_commit=COMMIT_B,
            )
        )
        result = self.run_cli(
            "has-candidate",
            "--manifest",
            self.candidate,
            "--freeerdp-package",
            PKG_333,
            "--source-commit",
            COMMIT_B,
        )
        self.assertEqual(result.returncode, 1)
        result = self.run_cli(
            "has-candidate",
            "--manifest",
            self.candidate,
            "--freeerdp-package",
            PKG_333_NEW,
            "--source-commit",
            COMMIT_B,
        )
        self.assert_ok(result)

    def test_errors_exit_2(self):
        result = self.run_cli(
            "has-candidate",
            "--manifest",
            self.tmp / "missing.json",
            "--freeerdp-package",
            PKG_333,
            "--source-commit",
            COMMIT_A,
        )
        self.assert_fail(result, 2)
        result = self.run_cli(
            "has-candidate",
            "--manifest",
            self.stable,
            "--freeerdp-package",
            PKG_333,
            "--source-commit",
            COMMIT_A,
        )
        self.assert_fail(result, 2)
        result = self.run_cli(
            "has-candidate",
            "--manifest",
            self.candidate,
            "--freeerdp-package",
            PKG_333,
            "--source-commit",
            "short",
        )
        self.assert_fail(result, 2)


class PromoteTest(ToolTestCase):
    def test_promote_copies_record_and_sets_metadata(self):
        self.add_candidate(make_record())
        candidate_before = self.candidate.read_bytes()
        stable_before = self.read(self.stable)["updated_at"]
        result = self.run_cli(
            "promote",
            "--candidate",
            self.candidate,
            "--stable",
            self.stable,
            "--build-id",
            "build-20261219T101500Z-12-abc1234",
            "--actor",
            "octocat",
            "--notes",
            "first stable",
        )
        self.assert_ok(result)
        # Candidate is never rewritten by promote.
        self.assertEqual(self.candidate.read_bytes(), candidate_before)
        stable = self.read(self.stable)
        self.assertEqual(len(stable["builds"]), 1)
        record = stable["builds"][0]
        self.assertEqual(record["build_id"], "build-20261219T101500Z-12-abc1234")
        self.assertEqual(record["sha256"], SHA_A)
        self.assertRegex(record["promoted_at"], TS_RE)
        self.assertEqual(record["promoted_by"], "octocat")
        self.assertEqual(record["notes"], "first stable")
        self.assertNotEqual(stable["updated_at"], stable_before)
        self.assertRegex(stable["updated_at"], TS_RE)
        self.assert_ok(self.run_cli("validate", "--manifest", self.stable))

    def test_promote_replaces_existing_same_package_abi_and_keeps_others(self):
        r1 = make_record(build_id="build-1", tag="build-1", source_commit=COMMIT_A)
        r2 = make_record(
            build_id="build-2",
            tag="build-2",
            source_commit=COMMIT_A,
            sha256=SHA_B,
            built_at="2026-12-19T12:00:00Z",
        )
        r3 = make_record(
            build_id="build-3",
            tag="build-3",
            freerdp_version="3.34.0",
            freerdp_package=PKG_334,
            abi_series="3.34",
        )
        self.add_candidate(r1)
        self.add_candidate(r2)
        self.add_candidate(r3)

        for build_id in ("build-1", "build-3"):
            self.assert_ok(
                self.run_cli(
                    "promote",
                    "--candidate",
                    self.candidate,
                    "--stable",
                    self.stable,
                    "--build-id",
                    build_id,
                    "--actor",
                    "alice",
                    "--notes",
                    "",
                )
            )
        self.assert_ok(
            self.run_cli(
                "promote",
                "--candidate",
                self.candidate,
                "--stable",
                self.stable,
                "--build-id",
                "build-2",
                "--actor",
                "bob",
                "--notes",
                "newer same package/abi",
            )
        )
        stable = self.read(self.stable)
        self.assertEqual(len(stable["builds"]), 2)
        by_key = {(b["freerdp_package"], b["abi_series"]): b for b in stable["builds"]}
        self.assertEqual(
            set(by_key), {(PKG_333, "3.33"), (PKG_334, "3.34")}
        )
        self.assertEqual(by_key[(PKG_333, "3.33")]["build_id"], "build-2")
        self.assertEqual(by_key[(PKG_333, "3.33")]["promoted_by"], "bob")
        self.assertEqual(by_key[(PKG_333, "3.33")]["notes"], "newer same package/abi")
        self.assertEqual(by_key[(PKG_334, "3.34")]["build_id"], "build-3")
        # Candidate still holds all candidates including build-1 (needed for rollback).
        candidate = self.read(self.candidate)
        self.assertEqual(
            sorted(b["build_id"] for b in candidate["builds"]),
            ["build-1", "build-2", "build-3"],
        )
        self.assert_ok(self.run_cli("validate", "--manifest", self.stable))

    def test_promote_rollback_to_previous_candidate_replaces_stable_record(self):
        self.add_candidate(make_record(build_id="build-1", tag="build-1"))
        self.add_candidate(
            make_record(build_id="build-2", tag="build-2", sha256=SHA_B)
        )
        for build_id, notes in (("build-2", "current"), ("build-1", "rollback")):
            self.assert_ok(
                self.run_cli(
                    "promote",
                    "--candidate",
                    self.candidate,
                    "--stable",
                    self.stable,
                    "--build-id",
                    build_id,
                    "--actor",
                    "release-bot",
                    "--notes",
                    notes,
                )
            )
        stable = self.read(self.stable)
        self.assertEqual(len(stable["builds"]), 1)
        self.assertEqual(stable["builds"][0]["build_id"], "build-1")
        self.assertEqual(stable["builds"][0]["notes"], "rollback")

    def test_promote_unknown_build_id_fails_without_changes(self):
        self.add_candidate(make_record())
        stable_before = self.stable.read_bytes()
        result = self.run_cli(
            "promote",
            "--candidate",
            self.candidate,
            "--stable",
            self.stable,
            "--build-id",
            "does-not-exist",
            "--actor",
            "alice",
            "--notes",
            "",
        )
        self.assert_fail(result, 2)
        self.assertEqual(self.stable.read_bytes(), stable_before)

    def test_promote_empty_actor_fails(self):
        self.add_candidate(make_record())
        result = self.run_cli(
            "promote",
            "--candidate",
            self.candidate,
            "--stable",
            self.stable,
            "--build-id",
            "build-20261219T101500Z-12-abc1234",
            "--actor",
            "   ",
            "--notes",
            "",
        )
        self.assert_fail(result, 2)

    def test_promote_rejects_swapped_manifests(self):
        self.add_candidate(make_record())
        result = self.run_cli(
            "promote",
            "--candidate",
            self.stable,
            "--stable",
            self.candidate,
            "--build-id",
            "build-20261219T101500Z-12-abc1234",
            "--actor",
            "alice",
            "--notes",
            "",
        )
        self.assert_fail(result, 2)


class ResolveTest(ToolTestCase):
    def resolve(self, manifest, version="3.33.1", package=PKG_333, build_id=None):
        args = [
            "resolve",
            "--manifest",
            manifest,
            "--freeerdp-version",
            version,
            "--freeerdp-package",
            package,
        ]
        if build_id is not None:
            args += ["--build-id", build_id]
        return self.run_cli(*args)

    def resolved_record(self, result):
        self.assert_ok(result)
        return json.loads(result.stdout)

    def test_exact_package_match_wins_over_newer_same_minor(self):
        exact_old = make_record(
            build_id="build-exact-old",
            tag="build-exact-old",
            sha256=SHA_A,
            built_at="2026-12-18T10:00:00Z",
            allow_same_minor=True,
        )
        same_minor_new = make_record(
            build_id="build-same-minor-new",
            tag="build-same-minor-new",
            freerdp_package=PKG_333_NEW,
            freerdp_version="3.33.2",
            sha256=SHA_B,
            built_at="2026-12-20T10:00:00Z",
            allow_same_minor=True,
        )
        self.add_candidate(same_minor_new)
        self.add_candidate(exact_old)
        record = self.resolved_record(self.resolve(self.candidate))
        self.assertEqual(record["build_id"], "build-exact-old")

    def test_exact_package_newest_built_at_wins(self):
        for i, built_at in enumerate(
            ("2026-12-18T10:00:00Z", "2026-12-20T10:00:00Z", "2026-12-19T10:00:00Z")
        ):
            self.add_candidate(
                make_record(
                    build_id=f"build-{i}",
                    tag=f"build-{i}",
                    sha256=[SHA_A, SHA_B, SHA_C][i],
                    built_at=built_at,
                )
            )
        record = self.resolved_record(self.resolve(self.candidate))
        self.assertEqual(record["build_id"], "build-1")
        self.assertEqual(record["built_at"], "2026-12-20T10:00:00Z")

    def test_same_minor_allowed_selects_newest_among_allowed(self):
        self.add_candidate(
            make_record(
                build_id="build-same-disallowed-newer",
                tag="build-same-disallowed-newer",
                freerdp_version="3.33.2",
                freerdp_package=PKG_333_NEW,
                sha256=SHA_A,
                built_at="2026-12-21T10:00:00Z",
                allow_same_minor=False,
            )
        )
        self.add_candidate(
            make_record(
                build_id="build-same-allowed-older",
                tag="build-same-allowed-older",
                freerdp_version="3.33.2",
                freerdp_package=PKG_333_NEW,
                sha256=SHA_B,
                built_at="2026-12-19T10:00:00Z",
                allow_same_minor=True,
            )
        )
        self.add_candidate(
            make_record(
                build_id="build-same-allowed-newer",
                tag="build-same-allowed-newer",
                freerdp_version="3.33.3",
                freerdp_package="3.33.3+dfsg-0ubuntu0.26.10.1",
                sha256=SHA_C,
                built_at="2026-12-20T10:00:00Z",
                allow_same_minor=True,
            )
        )
        record = self.resolved_record(
            self.resolve(self.candidate, version="3.33.1", package=PKG_333)
        )
        self.assertEqual(record["build_id"], "build-same-allowed-newer")

    def test_same_minor_disallowed_returns_none_exit_1(self):
        self.add_candidate(
            make_record(
                build_id="build-same-disallowed",
                tag="build-same-disallowed",
                freerdp_version="3.33.2",
                freerdp_package=PKG_333_NEW,
                allow_same_minor=False,
            )
        )
        result = self.resolve(self.candidate, version="3.33.1", package=PKG_333)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")

    def test_other_abi_series_never_selected_even_if_allow_same_minor(self):
        self.add_candidate(
            make_record(
                build_id="build-other-abi",
                tag="build-other-abi",
                freerdp_version="3.34.0",
                freerdp_package=PKG_334,
                abi_series="3.34",
                allow_same_minor=True,
                built_at="2026-12-21T10:00:00Z",
            )
        )
        result = self.resolve(self.candidate, version="3.33.1", package=PKG_333)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        # Even asking with a package from that record, version 3.33 forbids 3.34.
        result = self.resolve(self.candidate, version="3.33.1", package=PKG_334)
        self.assertEqual(result.returncode, 1)

    def test_exact_package_with_wrong_abi_series_is_never_selected(self):
        # Should fail manifest validation because abi_series must match version,
        # so craft a valid manifest whose package string coincidentally matches.
        self.add_candidate(
            make_record(
                build_id="build-other",
                tag="build-other",
                freerdp_version="3.34.0",
                freerdp_package=PKG_333,
                abi_series="3.34",
                allow_same_minor=True,
            )
        )
        result = self.resolve(self.candidate, version="3.33.1", package=PKG_333)
        self.assertEqual(result.returncode, 1)

    def test_pin_selects_exact_compatible_record(self):
        self.add_candidate(
            make_record(
                build_id="build-old",
                tag="build-old",
                sha256=SHA_A,
                built_at="2026-12-18T10:00:00Z",
            )
        )
        self.add_candidate(
            make_record(
                build_id="build-new",
                tag="build-new",
                sha256=SHA_B,
                built_at="2026-12-20T10:00:00Z",
            )
        )
        record = self.resolved_record(
            self.resolve(self.candidate, build_id="build-old")
        )
        self.assertEqual(record["build_id"], "build-old")

    def test_pin_same_minor_allowed_and_disallowed(self):
        self.add_candidate(
            make_record(
                build_id="build-allowed",
                tag="build-allowed",
                freerdp_version="3.33.2",
                freerdp_package=PKG_333_NEW,
                allow_same_minor=True,
            )
        )
        self.add_candidate(
            make_record(
                build_id="build-disallowed",
                tag="build-disallowed",
                freerdp_version="3.33.2",
                freerdp_package=PKG_333_NEW,
                sha256=SHA_B,
                allow_same_minor=False,
            )
        )
        record = self.resolved_record(
            self.resolve(self.candidate, build_id="build-allowed")
        )
        self.assertEqual(record["build_id"], "build-allowed")
        result = self.resolve(self.candidate, build_id="build-disallowed")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")

    def test_pin_other_abi_series_rejected(self):
        self.add_candidate(
            make_record(
                build_id="build-other-abi",
                tag="build-other-abi",
                freerdp_version="3.34.0",
                freerdp_package=PKG_334,
                abi_series="3.34",
                allow_same_minor=True,
            )
        )
        result = self.resolve(self.candidate, build_id="build-other-abi")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")

    def test_pin_missing_build_id_exit_1(self):
        self.add_candidate(make_record())
        result = self.resolve(self.candidate, build_id="missing")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")

    def test_stable_resolution_only_sees_promoted_records(self):
        self.add_candidate(make_record(build_id="build-candidate-only"))
        self.add_candidate(
            make_record(
                build_id="build-promoted",
                tag="build-promoted",
                freerdp_version="3.33.2",
                freerdp_package=PKG_333_NEW,
                sha256=SHA_B,
                allow_same_minor=True,
            )
        )
        self.assert_ok(
            self.run_cli(
                "promote",
                "--candidate",
                self.candidate,
                "--stable",
                self.stable,
                "--build-id",
                "build-promoted",
                "--actor",
                "alice",
                "--notes",
                "",
            )
        )
        record = self.resolved_record(
            self.resolve(self.stable, version="3.33.1", package=PKG_333)
        )
        self.assertEqual(record["build_id"], "build-promoted")
        self.assertEqual(record["promoted_by"], "alice")
        # Pinning the candidate-only build against stable returns none.
        result = self.resolve(self.stable, build_id="build-candidate-only")
        self.assertEqual(result.returncode, 1)

    def test_resolve_invalid_version_is_error_exit_2(self):
        self.add_candidate(make_record())
        result = self.resolve(self.candidate, version="3.33")
        self.assert_fail(result, 2)

    def test_resolve_invalid_manifest_is_error_exit_2(self):
        bad = self.write_manifest_file(
            "bad.json", make_manifest("candidate", [make_record(sha256="bad")])
        )
        self.assert_fail(self.resolve(bad), 2)


class FormattingAndAtomicityTest(ToolTestCase):
    def test_output_is_two_space_json_lf_with_trailing_newline(self):
        self.add_candidate(make_record())
        then_promote = self.run_cli(
            "promote",
            "--candidate",
            self.candidate,
            "--stable",
            self.stable,
            "--build-id",
            "build-20261219T101500Z-12-abc1234",
            "--actor",
            "alice",
            "--notes",
            "line1\nline2",
        )
        self.assert_ok(then_promote)
        for path in (self.candidate, self.stable):
            raw = path.read_bytes()
            self.assertNotIn(b"\r", raw)
            self.assertTrue(raw.endswith(b"\n"))
            text = raw.decode("utf-8")
            data = json.loads(text)
            self.assertEqual(text, json.dumps(data, indent=2, ensure_ascii=False) + "\n")
        # No temp files left behind.
        leftovers = [
            p.name
            for p in self.tmp.iterdir()
            if p.name.startswith(".channel-manifest-") or p.name.endswith(".tmp")
        ]
        self.assertEqual(leftovers, [])

    def test_resolve_stdout_is_json_with_trailing_newline(self):
        self.add_candidate(make_record())
        result = self.run_cli(
            "resolve",
            "--manifest",
            self.candidate,
            "--freeerdp-version",
            "3.33.1",
            "--freeerdp-package",
            PKG_333,
        )
        self.assert_ok(result)
        self.assertTrue(result.stdout.endswith("\n"))
        record = json.loads(result.stdout)
        self.assertEqual(record["build_id"], "build-20261219T101500Z-12-abc1234")
        self.assertEqual(result.stdout, json.dumps(record, indent=2) + "\n")


if __name__ == "__main__":
    unittest.main(verbosity=2)
