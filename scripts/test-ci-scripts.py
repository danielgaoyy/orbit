#!/usr/bin/env python3
"""Unit tests for CI helper scripts (`ci-detect-changes.py`, `prune-gh-caches.py`, `verify-release-gate.py`)."""

from __future__ import annotations

import importlib.util
import io
import json
import os
import sys
import unittest
from contextlib import redirect_stdout
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch

SCRIPTS_DIR = Path(__file__).resolve().parent


def load_module(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


detect = load_module("ci_detect_changes", "ci-detect-changes.py")
prune = load_module("prune_gh_caches", "prune-gh-caches.py")
gate = load_module("verify_release_gate", "verify-release-gate.py")


class DetectChangesTests(unittest.TestCase):
    def test_version_bump_with_changelog_passes(self) -> None:
        self.assertEqual(len(detect.VERSION_BUMP_FILES), 10)
        files = sorted(detect.VERSION_BUMP_FILES | {"CHANGELOG.md"})
        patches = {
            "Cargo.toml": '-version = "0.16.6"\n+version = "0.16.7"',
            "apps/docs/src/data/landing-copy.ts": (
                '-export const ORBIT_VERSION = "v0.16.6";\n+export const ORBIT_VERSION = "v0.16.7";'
            ),
            "apps/ios/project.yml": '-MARKETING_VERSION: "0.16.6"\n+MARKETING_VERSION: "0.16.7"',
            "apps/ios/Sources/Store/OrbitIosStore.swift": (
                '-CFBundleShortVersionString"] as? String ?? "0.16.6"\n'
                '+CFBundleShortVersionString"] as? String ?? "0.16.7"'
            ),
            "apps/macos/project.yml": '-MARKETING_VERSION: "0.16.6"\n+MARKETING_VERSION: "0.16.7"',
        }
        self.assertTrue(detect.is_pure_version_bump(files, patches))

    def test_changelog_only_is_not_version_bump(self) -> None:
        self.assertFalse(detect.is_pure_version_bump(["CHANGELOG.md"], {}))

    def test_smuggled_code_edit_with_changelog_rejected(self) -> None:
        files = ["CHANGELOG.md", "Cargo.toml"]
        patches = {
            "Cargo.toml": '-version = "0.16.6"\n+version = "0.16.7"\n+lto = false',
        }
        self.assertFalse(detect.is_pure_version_bump(files, patches))

    def test_bump_set_matches_release_gate_allowlist(self) -> None:
        self.assertEqual(
            detect.VERSION_BUMP_FILES | detect.RELEASE_NOTES_FILES,
            gate.ALLOWED_RELEASE_BUMP_FILES,
        )

    def test_backend_rust_pr_skips_untouched_mobile_and_docs(self) -> None:
        buf = io.StringIO()
        with (
            patch.object(sys, "argv", ["ci-detect-changes.py", "crates/orbit-daemon/src/lib.rs"]),
            patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}, clear=False),
            redirect_stdout(buf),
        ):
            rc = detect.main()
        self.assertEqual(rc, 0)
        out = json.loads(buf.getvalue())["outputs"]
        self.assertEqual(out["rust_core"], "true")
        self.assertEqual(out["desktop"], "false")
        self.assertEqual(out["ios"], "false")
        self.assertEqual(out["macos_native"], "false")
        self.assertEqual(out["android"], "false")
        self.assertEqual(out["harmony_app"], "false")
        self.assertEqual(out["docs_site"], "false")
        for retired_key in ("windows_rust", "windows_packaging", "windows_frontend", "tauri_rust"):
            self.assertNotIn(retired_key, out)

    def test_client_core_and_docs_trigger_desktop_output(self) -> None:
        for touched in (
            "apps/docs/src/data/landing-copy.ts",
            "crates/orbit-client-core/src/lib.rs",
            "assets/i18n/en.json",
            "scripts/check-version-sync.mjs",
        ):
            buf = io.StringIO()
            with (
                patch.object(sys, "argv", ["ci-detect-changes.py", touched]),
                patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}, clear=False),
                redirect_stdout(buf),
            ):
                rc = detect.main()
            self.assertEqual(rc, 0)
            out = json.loads(buf.getvalue())["outputs"]
            self.assertEqual(out["desktop"], "true", f"Expected desktop=true for {touched}")


class PruneCachesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = datetime(2026, 12, 23, 0, 0, tzinfo=timezone.utc)

    def make_cache(
        self,
        cid: int,
        key: str,
        size_mib: float,
        *,
        ref: str = "refs/heads/main",
        hours_ago: float = 1,
        created_hours_ago: float | None = None,
    ) -> dict:
        accessed = (self.now - timedelta(hours=hours_ago)).isoformat().replace("+00:00", "Z")
        ch = hours_ago if created_hours_ago is None else created_hours_ago
        created = (self.now - timedelta(hours=ch)).isoformat().replace("+00:00", "Z")
        return {
            "id": cid,
            "key": key,
            "ref": ref,
            "size_in_bytes": int(size_mib * 1024 * 1024),
            "last_accessed_at": accessed,
            "created_at": created,
        }

    def test_deduplicates_gradle_npm_and_rust_preserving_release_caches(self) -> None:
        caches = [
            self.make_cache(1, "gradle-transforms-v1-old", 200, created_hours_ago=20),
            self.make_cache(2, "gradle-transforms-v1-new", 200, created_hours_ago=2),
            self.make_cache(3, "gradle-home-v1|Linux-X64|android-old", 47, created_hours_ago=10),
            self.make_cache(4, "gradle-home-v1|Linux-X64|android-new", 47, created_hours_ago=1),
            self.make_cache(5, "npm-Linux-old", 86, created_hours_ago=12),
            self.make_cache(6, "npm-Linux-new", 86, created_hours_ago=1),
            self.make_cache(7, "v0-rust-orbit-rel-macos-native-Darwin-arm64-aaa-bbb", 400, created_hours_ago=48),
            self.make_cache(8, "v0-rust-orbit-rust-unit-Linux-x64-111-222", 200, created_hours_ago=3),
            self.make_cache(9, "tag-cache", 100, ref="refs/tags/v0.16.7"),
        ]
        victims = prune.select_caches_to_delete(caches, now=self.now, budget_bytes=2000 * 1024 * 1024)
        victim_ids = {c["id"] for c in victims}
        self.assertEqual(victim_ids, {1, 3, 5, 9})

    def test_budget_evicts_gradle_before_release_rust_cache(self) -> None:
        caches = [
            self.make_cache(10, "gradle-transforms-v1-new", 300, hours_ago=1),
            self.make_cache(11, "v0-rust-orbit-rel-apple-Darwin-arm64-aa-bb", 600, hours_ago=24),
        ]
        victims = prune.select_caches_to_delete(caches, now=self.now, budget_bytes=650 * 1024 * 1024)
        self.assertEqual([c["id"] for c in victims], [10])


class VerifyReleaseGateTests(unittest.TestCase):
    def test_walks_past_pure_release_bump_commit(self) -> None:
        def fake_git(args: list[str]) -> str:
            if args[:3] == ["show", "-s", "--format=%s"]:
                return "chore(release): prepare v0.16.7 (#361)" if args[3] == "rel1" else "feat: core fix (#360)"
            if args[:4] == ["diff-tree", "--no-commit-id", "--name-only", "-r"]:
                return "CHANGELOG.md\nCargo.toml\n"
            if args[:2] == ["rev-parse", "rel1^1"]:
                return "feat1"
            raise AssertionError(args)

        sha, _ = gate.find_verified_code_commit(head_sha="rel1", git_fn=fake_git)
        self.assertEqual(sha, "feat1")

    def test_rejects_non_bump_file_in_release_commit(self) -> None:
        def fake_git(args: list[str]) -> str:
            if args[:3] == ["show", "-s", "--format=%s"]:
                return "chore(release): prepare v0.16.7 (#361)"
            if args[:4] == ["diff-tree", "--no-commit-id", "--name-only", "-r"]:
                return "Cargo.toml\ncrates/orbit-cli/src/main.rs\n"
            raise AssertionError(args)

        sha, reason = gate.find_verified_code_commit(head_sha="rel1", git_fn=fake_git)
        self.assertIsNone(sha)
        self.assertIn("non-bump", reason)

    def test_check_ci_run_green_rejects_short_circuited_job(self) -> None:
        def fake_api(path: str) -> dict:
            if "/runs?" in path:
                return {"workflow_runs": [{"id": 99, "status": "completed", "conclusion": "success"}]}
            return {
                "jobs": [
                    {
                        "name": name,
                        "conclusion": "success",
                        "steps": (
                            [{"name": "Skip E2E when no Rust files changed", "conclusion": "success"}]
                            if name == "E2E (Pitfall Regressions)"
                            else [{"name": "Run checks", "conclusion": "success"}]
                        ),
                    }
                    for name in gate.REQUIRED_CHECK_NAMES
                ]
            }

        ok, reason = gate.check_ci_run_green(repo="o/r", sha="deadbeef", api_fn=fake_api)
        self.assertFalse(ok)
        self.assertIn("short-circuited", reason)

    def test_check_ci_run_green_accepts_full_green_run(self) -> None:
        def fake_api(path: str) -> dict:
            if "/runs?" in path:
                return {"workflow_runs": [{"id": 100, "status": "completed", "conclusion": "success"}]}
            return {
                "jobs": [
                    {
                        "name": name,
                        "conclusion": "success",
                        "steps": [
                            {"name": "Skip E2E when no Rust files changed", "conclusion": "skipped"},
                            {"name": "Run checks", "conclusion": "success"},
                        ],
                    }
                    for name in gate.REQUIRED_CHECK_NAMES
                ]
            }

        ok, reason = gate.check_ci_run_green(repo="o/r", sha="deadbeef", api_fn=fake_api)
        self.assertTrue(ok)
        self.assertIn("run 100", reason)


if __name__ == "__main__":
    unittest.main()
