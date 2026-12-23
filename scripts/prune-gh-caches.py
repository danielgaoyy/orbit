#!/usr/bin/env python3
"""Prune stale, tag-scoped, duplicate, and over-budget GitHub Actions caches.

Designed to run in `.github/workflows/nightly.yml` (and runnable locally with
`--dry-run`) so the repository stays comfortably below GitHub's 10 GiB limit
and release Rust caches are never silently evicted.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from typing import Callable


def cache_dedup_prefix(key: str) -> str | None:
    """Return the deduplication group prefix for a `refs/heads/main` cache key."""
    if key.startswith("npm-"):
        parts = key.split("-")
        return "-".join(parts[:2]) if len(parts) >= 2 else key
    if key.startswith("v0-rust-"):
        parts = key.split("-")
        return "-".join(parts[:-2]) if len(parts) > 3 else key
    for prefix in (
        "gradle-transforms-v1",
        "gradle-dependencies-v1",
        "gradle-generated-gradle-jars-v1",
        "gradle-kotlin-dsl-v1",
        "gradle-groovy-dsl-v1",
        "gradle-instrumented-jars-v1",
    ):
        if key.startswith(f"{prefix}-"):
            return prefix
    if key.startswith("gradle-home-v1|"):
        return "gradle-home-v1"
    if key.startswith("ohos-sdk-"):
        return "ohos-sdk"
    return None


def eviction_priority(cache: dict) -> int:
    """Lower numbers are evicted first if total size still exceeds the budget."""
    key = cache.get("key", "")
    if key.startswith("gradle-transforms-v1"):
        return 10
    if key.startswith("gradle-home-v1"):
        return 20
    if key.startswith(
        (
            "gradle-generated-gradle-jars-v1",
            "gradle-kotlin-dsl-v1",
            "gradle-groovy-dsl-v1",
            "gradle-instrumented-jars-v1",
        )
    ):
        return 30
    if key.startswith("npm-"):
        return 40
    if key.startswith("gradle-dependencies-v1") or key.startswith("gradle-"):
        return 50
    if key.startswith("v0-rust-orbit-rel-"):
        return 90
    if key.startswith("v0-rust-"):
        return 70
    return 60


def select_caches_to_delete(
    caches: list[dict],
    *,
    now: datetime,
    budget_bytes: int,
) -> list[dict]:
    """Deterministically choose caches to delete without exceeding `budget_bytes`."""
    to_delete: list[dict] = []
    deleted_ids: set[int] = set()

    def mark(cache: dict) -> None:
        cid = cache["id"]
        if cid not in deleted_ids:
            deleted_ids.add(cid)
            to_delete.append(cache)

    # Pass 1: tag-scoped caches (unreadable across tags), stale PR caches,
    # legacy node-cache entries, non-main gradle-transforms, and caches > 7d idle.
    for cache in caches:
        ref = cache.get("ref", "")
        key = cache.get("key", "")
        accessed = datetime.fromisoformat(cache["last_accessed_at"].replace("Z", "+00:00"))
        age = now - accessed
        if (
            "refs/tags/" in ref
            or (ref.startswith("refs/pull/") and age > timedelta(hours=12))
            or (key.startswith("node-cache-") and age > timedelta(hours=12))
            or (key.startswith("gradle-transforms-") and ref != "refs/heads/main")
            or age > timedelta(days=7)
        ):
            mark(cache)

    # Pass 2: on `refs/heads/main`, retain only the newest cache per logical prefix.
    groups: dict[str, list[dict]] = {}
    for cache in caches:
        if cache["id"] in deleted_ids or cache.get("ref") != "refs/heads/main":
            continue
        prefix = cache_dedup_prefix(cache.get("key", ""))
        if prefix is None:
            continue
        groups.setdefault(prefix, []).append(cache)

    for items in groups.values():
        if len(items) > 1:
            items.sort(key=lambda item: item.get("created_at", ""), reverse=True)
            for old in items[1:]:
                mark(old)

    # Pass 3: enforce total repository budget, evicting lower-priority / oldest caches first.
    remaining = [c for c in caches if c["id"] not in deleted_ids]
    total_size = sum(c.get("size_in_bytes", 0) for c in remaining)
    if total_size > budget_bytes:
        remaining.sort(
            key=lambda item: (
                eviction_priority(item),
                item.get("last_accessed_at", ""),
            )
        )
        for candidate in remaining:
            if total_size <= budget_bytes:
                break
            mark(candidate)
            total_size -= candidate.get("size_in_bytes", 0)

    return to_delete


def list_repo_caches(repo: str) -> list[dict]:
    caches: list[dict] = []
    page = 1
    while True:
        raw = subprocess.check_output(
            ["gh", "api", f"repos/{repo}/actions/caches?per_page=100&page={page}"],
            text=True,
        )
        batch = json.loads(raw).get("actions_caches", [])
        if not batch:
            break
        caches.extend(batch)
        if len(batch) < 100:
            break
        page += 1
    return caches


def delete_repo_cache(repo: str, cache_id: int) -> None:
    subprocess.run(
        ["gh", "api", "-X", "DELETE", f"repos/{repo}/actions/caches/{cache_id}"],
        check=False,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def main(
    argv: list[str] | None = None,
    *,
    lister: Callable[[str], list[dict]] = list_repo_caches,
    deleter: Callable[[str, int], None] = delete_repo_cache,
) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo",
        default=os.environ.get("GITHUB_REPOSITORY", ""),
        help="GitHub repository in OWNER/REPO format",
    )
    parser.add_argument(
        "--budget-gib",
        type=float,
        default=8.5,
        help="Maximum allowed total cache size in GiB after pruning (default: 8.5)",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Report caches that would be deleted without issuing DELETE calls",
    )
    args = parser.parse_args(argv)

    if not args.repo:
        print("[prune-gh-caches] error: --repo or GITHUB_REPOSITORY is required.", file=sys.stderr)
        return 2

    caches = lister(args.repo)
    budget_bytes = int(args.budget_gib * (1024**3))
    victims = select_caches_to_delete(
        caches,
        now=datetime.now(timezone.utc),
        budget_bytes=budget_bytes,
    )
    freed = sum(c.get("size_in_bytes", 0) for c in victims)
    initial_total = sum(c.get("size_in_bytes", 0) for c in caches)
    remaining_total = initial_total - freed

    for victim in victims:
        size_mib = victim.get("size_in_bytes", 0) / (1024 * 1024)
        action = "Would delete" if args.dry_run else "Deleting"
        print(f"{action} {victim['id']} ({size_mib:.1f} MiB) ref={victim.get('ref')} key={victim.get('key')}")
        if not args.dry_run:
            deleter(args.repo, victim["id"])

    print(
        f"Pruned {len(victims)} cache(s), freed {freed / (1024 * 1024):.1f} MiB "
        f"(total: {initial_total / (1024**3):.2f} GiB -> {remaining_total / (1024**3):.2f} GiB, "
        f"budget: {args.budget_gib:.2f} GiB, scanned: {len(caches)})."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
