#!/usr/bin/env python3
"""Fail-closed release CI gate checking whether main CI already validated HEAD.

When `release.yml` runs on a `refs/tags/v*` push, this script walks back past
pure `chore(release):` version-bump commits (verifying every touched file is in
`VERSION_BUMP_FILES | {"CHANGELOG.md"}`) to locate the latest code commit on
`main`. If that commit has a completed, green `ci.yml` push run on `main`
where all 6 required checks actually succeeded (none skipped/failed/cancelled),
it emits `skip_full_tests=true` so `release.yml` skips redundant Rust unit,
4-shard E2E, and Desktop frontend compilation.

On any uncertainty (manual dispatch, non-tag ref, unexpected diff, API error,
missing/incomplete/red run), it fails closed with `skip_full_tests=false`.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys

ALLOWED_RELEASE_BUMP_FILES = {
    "CHANGELOG.md",
    "Cargo.toml",
    "Cargo.lock",
    "apps/desktop/package.json",
    "apps/desktop/package-lock.json",
    "apps/docs/package.json",
    "apps/docs/package-lock.json",
    "apps/docs/src/data/landing-copy.ts",
    "apps/desktop/src-tauri/Cargo.toml",
    "apps/desktop/src-tauri/Cargo.lock",
    "apps/desktop/src-tauri/tauri.conf.json",
    "apps/desktop/src/components/settings/general-section.tsx",
    "apps/desktop/src/lib/ipc/client.ts",
    "apps/desktop/scripts/smoke-render.mjs",
    "apps/android/app/build.gradle.kts",
    "apps/harmony/AppScope/app.json5",
    "apps/ios/project.yml",
    "apps/ios/Sources/Store/OrbitIosStore.swift",
    "apps/macos/project.yml",
}

REQUIRED_CHECK_NAMES = {
    "Rust Format, Clippy & Unit Tests",
    "E2E (Pitfall Regressions)",
    "E2E (Relay E2EE & Isolation)",
    "E2E (Orchestration & Fleet Mesh)",
    "E2E (Workspace Sync & Worktree)",
    "Desktop Frontend Typecheck & Build",
}

MAX_RELEASE_COMMIT_HOPS = 5


def git_output(args: list[str]) -> str:
    return subprocess.check_output(["git", *args], text=True, stderr=subprocess.DEVNULL).strip()


def gh_api_json(path: str) -> dict:
    raw = subprocess.check_output(["gh", "api", path], text=True, stderr=subprocess.DEVNULL)
    return json.loads(raw)


def find_verified_code_commit(
    *,
    head_sha: str,
    max_hops: int = MAX_RELEASE_COMMIT_HOPS,
    git_fn=git_output,
) -> tuple[str | None, str]:
    """Return `(feature_sha, reason)` walking back past pure release-bump commits."""
    current = head_sha
    for _ in range(max_hops):
        subject = git_fn(["show", "-s", "--format=%s", current]).strip()
        if not subject.startswith("chore(release):"):
            return current, f"code commit {current[:8]} ({subject})"
        changed_raw = git_fn(["diff-tree", "--no-commit-id", "--name-only", "-r", current])
        changed = [line.strip() for line in changed_raw.splitlines() if line.strip()]
        if not changed or not all(f in ALLOWED_RELEASE_BUMP_FILES for f in changed):
            unexpected = [f for f in changed if f not in ALLOWED_RELEASE_BUMP_FILES]
            return None, f"release commit {current[:8]} touched non-bump file(s): {unexpected[:5]}"
        parent = git_fn(["rev-parse", f"{current}^1"]).strip()
        if not parent or parent == current:
            return None, f"could not resolve parent of {current[:8]}"
        current = parent
    return None, f"exceeded {max_hops} consecutive chore(release): commits"


def _verify_workflow_run_jobs(
    *,
    repo: str,
    run_id: int,
    api_fn=gh_api_json,
) -> tuple[bool, str]:
    jobs_data = api_fn(f"repos/{repo}/actions/runs/{run_id}/jobs?per_page=100")
    jobs = jobs_data.get("jobs", [])
    by_name = {j.get("name"): j for j in jobs}
    missing = sorted(name for name in REQUIRED_CHECK_NAMES if name not in by_name)
    if missing:
        return False, f"ci.yml run {run_id} missing required jobs: {missing}"

    bad = []
    for name in sorted(REQUIRED_CHECK_NAMES):
        job = by_name[name]
        if job.get("conclusion") != "success":
            bad.append(f"{name}={job.get('conclusion')}")
            continue
        # Guard against short-circuited jobs reporting success without executing tests.
        steps = job.get("steps", [])
        if any("Skip " in s.get("name", "") and s.get("conclusion") == "success" for s in steps):
            bad.append(f"{name}=short-circuited")
        if any("Short-circuit note" in s.get("name", "") and s.get("conclusion") == "success" for s in steps):
            bad.append(f"{name}=short-circuited")
    if bad:
        return False, f"ci.yml run {run_id} did not execute full required checks: {bad}"
    return True, f"ci.yml run {run_id}"


def check_ci_run_green(
    *,
    repo: str,
    sha: str,
    api_fn=gh_api_json,
    git_fn=git_output,
) -> tuple[bool, str]:
    runs_data = api_fn(
        f"repos/{repo}/actions/workflows/ci.yml/runs?head_sha={sha}&event=push&branch=main&per_page=10"
    )
    runs = runs_data.get("workflow_runs", [])
    green_run = next(
        (r for r in runs if r.get("status") == "completed" and r.get("conclusion") == "success"),
        None,
    )
    if green_run is not None:
        ok, detail = _verify_workflow_run_jobs(repo=repo, run_id=green_run["id"], api_fn=api_fn)
        if ok:
            return True, f"verified via green main {detail} on {sha[:8]}"
        return False, detail

    # Fail-closed fast path for immediate post-merge releases: if `main`'s push CI run has not
    # finished yet, check whether `sha` is the exact merged commit of a PR targeting `main` whose
    # PR head commit has an identical Git tree SHA (bit-for-bit identical code) AND passed all 6
    # required CI checks without short-circuiting.
    try:
        target_tree = git_fn(["rev-parse", f"{sha}^{{tree}}"]).strip()
    except Exception:
        target_tree = ""
    if not target_tree:
        return False, f"no completed green ci.yml push run on main for {sha[:8]}"

    try:
        pulls = api_fn(f"repos/{repo}/commits/{sha}/pulls")
    except Exception:
        pulls = []
    if not isinstance(pulls, list):
        pulls = []

    for pr in pulls:
        if not pr.get("merged_at"):
            continue
        if (pr.get("base") or {}).get("ref") != "main":
            continue
        if pr.get("merge_commit_sha") != sha:
            continue
        pr_head_sha = (pr.get("head") or {}).get("sha", "")
        pr_number = pr.get("number")
        if not pr_head_sha:
            continue
        try:
            head_commit = api_fn(f"repos/{repo}/commits/{pr_head_sha}")
            pr_head_tree = ((head_commit.get("commit") or {}).get("tree") or {}).get("sha", "")
        except Exception:
            continue
        if not pr_head_tree or pr_head_tree != target_tree:
            continue
        try:
            pr_runs_data = api_fn(
                f"repos/{repo}/actions/workflows/ci.yml/runs?head_sha={pr_head_sha}&event=pull_request&per_page=10"
            )
        except Exception:
            continue
        pr_green = next(
            (
                r
                for r in pr_runs_data.get("workflow_runs", [])
                if r.get("status") == "completed" and r.get("conclusion") == "success"
            ),
            None,
        )
        if pr_green is None:
            continue
        ok, detail = _verify_workflow_run_jobs(repo=repo, run_id=pr_green["id"], api_fn=api_fn)
        if ok:
            return (
                True,
                f"verified via green merged PR #{pr_number} {detail} (matching tree {target_tree[:8]} on {sha[:8]})",
            )

    return False, f"no completed green ci.yml push run on main (or identical-tree merged PR run) for {sha[:8]}"


def write_outputs(outputs: dict[str, str], reason: str) -> None:
    gh_out = os.environ.get("GITHUB_OUTPUT")
    if gh_out:
        with open(gh_out, "a", encoding="utf-8") as fh:
            for k, v in outputs.items():
                fh.write(f"{k}={v}\n")
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_path:
        with open(summary_path, "a", encoding="utf-8") as fh:
            fh.write("### Release Test Gate\n\n")
            fh.write(f"- `skip_full_tests`: `{outputs['skip_full_tests']}`\n")
            fh.write(f"- `verified_sha`: `{outputs.get('verified_sha', '')}`\n")
            fh.write(f"- Reason: {reason}\n")
    print(json.dumps({"outputs": outputs, "reason": reason}, indent=2))


def main() -> int:
    ref = os.environ.get("GITHUB_REF", "")
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    event = os.environ.get("GITHUB_EVENT_NAME", "")

    if event != "push" or not ref.startswith("refs/tags/v"):
        write_outputs(
            {"skip_full_tests": "false", "verified_sha": ""},
            f"non-tag release event ({event}, ref={ref}); running full test suites",
        )
        return 0

    if not repo:
        write_outputs(
            {"skip_full_tests": "false", "verified_sha": ""},
            "GITHUB_REPOSITORY missing; failing closed to full test suites",
        )
        return 0

    try:
        head_sha = git_output(["rev-parse", "HEAD"])
        feature_sha, walk_reason = find_verified_code_commit(head_sha=head_sha)
        if not feature_sha:
            write_outputs({"skip_full_tests": "false", "verified_sha": ""}, walk_reason)
            return 0
        ok, ci_reason = check_ci_run_green(repo=repo, sha=feature_sha)
        write_outputs(
            {"skip_full_tests": "true" if ok else "false", "verified_sha": feature_sha if ok else ""},
            ci_reason,
        )
    except Exception as exc:
        write_outputs(
            {"skip_full_tests": "false", "verified_sha": ""},
            f"gate check error ({exc}); failing closed to full test suites",
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
