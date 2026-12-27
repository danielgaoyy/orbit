#!/usr/bin/env python3
"""Deterministic path & change classifier for GitHub Actions CI.

Computes exact scope booleans (`docs_only`, `version_bump_only`, `release_bump_push`,
`rust_core`, `desktop`, `tauri_rust`, `windows_rust`, `windows_frontend`, `ios`, `android`,
`bindings_sync`) and writes them to `$GITHUB_OUTPUT` (or stdout when run locally).
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys

VERSION_BUMP_FILES = {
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

RELEASE_NOTES_FILES = {
    "CHANGELOG.md",
}

SENSITIVE_VERSION_FILES = {
    "Cargo.toml",
    "apps/desktop/src-tauri/Cargo.toml",
    # Also carries Windows NSIS/MSI bundle config: only pure `"version"` edits may skip Windows CI.
    "apps/desktop/src-tauri/tauri.conf.json",
    "apps/desktop/src/components/settings/general-section.tsx",
    "apps/desktop/src/lib/ipc/client.ts",
    "apps/desktop/scripts/smoke-render.mjs",
    "apps/docs/src/data/landing-copy.ts",
    # Also wires OrbitAppleKit packages, XCFramework links, and deployment targets: only pure version bumps may skip Apple CI.
    "apps/ios/project.yml",
    "apps/ios/Sources/Store/OrbitIosStore.swift",
    "apps/macos/project.yml",
}

VERSION_LINE_RE = re.compile(
    r'(version\s*=\s*"\d+\.\d+\.\d+"|"version":\s*"\d+\.\d+\.\d+",?\s*$|daemon_version:\s*"\d+\.\d+\.\d+"|core_version:\s*"\d+\.\d+\.\d+"|'
    r'return\s+"\d+\.\d+\.\d+"|get_app_version",\s*"\d+\.\d+\.\d+"|normalizeSemver\(storeAppVersion\)\s*\?\?\s*"\d+\.\d+\.\d+"|'
    r'CFBundleShortVersionString"\]\s+as\?\s+String\s+\?\?\s+"\d+\.\d+\.\d+"|'
    r'MARKETING_VERSION:\s*"\d+\.\d+\.\d+"|CURRENT_PROJECT_VERSION:\s*"\d+"|'
    r'export const ORBIT_VERSION\s*=\s*"v\d+\.\d+\.\d+";|export const ORBIT_VERSION_SHORT\s*=\s*"v\d+\.\d+";)'
)

# Release-coupled Windows packaging / installer / signing files. Editing any of these must
# always run the native Windows CI job (and the macOS Tauri job where Tauri config is shared),
# because they otherwise only execute for real inside `release.yml` on tag pushes.
WINDOWS_RELEASE_COUPLED_FILES = {
    ".github/workflows/release.yml",
    "apps/desktop/src-tauri/tauri.conf.json",
    "scripts/verify-release-artifacts.sh",
    "scripts/windows-sign.ps1",
    "scripts/windows-release-smoke.ps1",
    "scripts/windows-daemon-roles.txt",
    "scripts/check-windows-guards.mjs",
    "deploy/install.ps1",
    "apps/desktop/package.json",
    "apps/desktop/package-lock.json",
}
WINDOWS_RELEASE_COUPLED_PREFIXES = ("apps/desktop/src-tauri/windows/",)

TAURI_RELEASE_COUPLED_FILES = {
    ".github/workflows/release.yml",
    "apps/desktop/src-tauri/tauri.conf.json",
}


def run_cmd(args: list[str]) -> str:
    return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL).strip()


def matches_any(files: list[str], prefixes: tuple[str, ...], exact: set[str] | None = None) -> bool:
    exact = exact or set()
    for f in files:
        if f in exact:
            return True
        if any(f.startswith(p) for p in prefixes):
            return True
    return False


def is_doc_file(path: str) -> bool:
    if path.startswith(("docs/", "apps/docs/")):
        return True
    if path.endswith(".md") and not path.startswith(".github/"):
        return True
    return path in {"LICENSE", "LICENSE-APACHE", "LICENSE-MIT"}


def pr_files_via_api(repo: str, pr_number: str) -> tuple[list[str], dict[str, str]]:
    raw = run_cmd(["gh", "api", "--paginate", f"repos/{repo}/pulls/{pr_number}/files"])
    # `gh api --paginate` may concatenate multiple JSON arrays if > 30 files; handle both forms.
    decoder = json.JSONDecoder()
    idx = 0
    items: list[dict] = []
    while idx < len(raw):
        while idx < len(raw) and raw[idx].isspace():
            idx += 1
        if idx >= len(raw):
            break
        obj, idx = decoder.raw_decode(raw, idx)
        if isinstance(obj, list):
            items.extend(obj)
    filenames = [it["filename"] for it in items if "filename" in it]
    patches = {it["filename"]: it.get("patch", "") for it in items if "filename" in it}
    return filenames, patches


def is_pure_version_bump(files: list[str], patches: dict[str, str]) -> bool:
    allowed = VERSION_BUMP_FILES | RELEASE_NOTES_FILES
    if not files or not all(f in allowed for f in files):
        return False
    # Require at least one actual version-bump file so CHANGELOG-only PRs stay `docs_only`.
    if not any(f in VERSION_BUMP_FILES for f in files):
        return False
    # Guard against sneaking non-version code changes inside the sensitive code/manifest files.
    for f in files:
        if f not in SENSITIVE_VERSION_FILES:
            continue
        patch = patches.get(f, "")
        if not patch:
            return False
        changed_lines = [
            line[1:]
            for line in patch.splitlines()
            if (line.startswith("+") or line.startswith("-"))
            and not line.startswith("+++")
            and not line.startswith("---")
        ]
        if not changed_lines:
            return False
        if not all(VERSION_LINE_RE.search(line) for line in changed_lines):
            return False
    return True


def main() -> int:
    event = os.environ.get("GITHUB_EVENT_NAME", "local")
    ref = os.environ.get("GITHUB_REF", "")
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    pr_number = os.environ.get("PR_NUMBER", "")
    commit_msg = os.environ.get("HEAD_COMMIT_MSG", "")

    files: list[str] = []
    patches: dict[str, str] = {}
    fallback_all = False

    if len(sys.argv) > 1:
        files = sys.argv[1:]
    elif event == "pull_request" and repo and pr_number:
        try:
            files, patches = pr_files_via_api(repo, pr_number)
        except Exception as exc:
            print(f"[ci-detect-changes] API lookup failed ({exc}); running full matrix.", file=sys.stderr)
            fallback_all = True
    elif event == "push":
        try:
            out = run_cmd(["git", "diff", "--name-only", "HEAD~1", "HEAD"])
            files = [line for line in out.splitlines() if line.strip()]
        except Exception:
            fallback_all = True
    else:
        fallback_all = True

    release_bump_push = (
        event == "push"
        and ref == "refs/heads/main"
        and commit_msg.lstrip().startswith("chore(release):")
    )

    if fallback_all:
        outputs = {
            "docs_only": "false",
            "version_bump_only": "false",
            "release_bump_push": "true" if release_bump_push else "false",
            "rust_core": "false" if release_bump_push else "true",
            "desktop": "true",
            "docs_site": "true",
            "tauri_rust": "false" if release_bump_push else "true",
            "windows_rust": "false" if release_bump_push else "true",
            "windows_packaging": "false" if release_bump_push else "true",
            "windows_frontend": "false" if release_bump_push else "true",
            "ios": "false" if release_bump_push else "true",
            "ios_swift": "false" if release_bump_push else "true",
            "macos_native": "false" if release_bump_push else "true",
            "android": "false" if release_bump_push else "true",
            "android_app": "false" if release_bump_push else "true",
            "harmony_app": "false" if release_bump_push else "true",
            "bindings_sync": "false" if release_bump_push else "true",
        }
    else:
        docs_only = event == "pull_request" and bool(files) and all(is_doc_file(f) for f in files)
        version_bump_only = (
            event == "pull_request" and not docs_only and is_pure_version_bump(files, patches)
        )
        is_main_code_push = event == "push" and ref == "refs/heads/main" and not release_bump_push

        # On non-release pushes to `main`, run full platform checks so main caches stay warm.
        if is_main_code_push:
            outputs = {
                "docs_only": "false",
                "version_bump_only": "false",
                "release_bump_push": "false",
                "rust_core": "true",
                "desktop": "true",
                "docs_site": "true",
                "tauri_rust": "true",
                "windows_rust": "true",
                "windows_packaging": "true",
                "windows_frontend": "true",
                "ios": "true",
                "ios_swift": "true",
                "macos_native": "true",
                "android": "true",
                "android_app": "true",
                "harmony_app": "true",
                "bindings_sync": "true",
            }
        elif release_bump_push:
            # Release tag push follows seconds later and runs full CI + all platform builds.
            outputs = {
                "docs_only": "false",
                "version_bump_only": "true",
                "release_bump_push": "true",
                "rust_core": "false",
                "desktop": "true",
                "docs_site": "true",
                "tauri_rust": "false",
                "windows_rust": "false",
                "windows_packaging": "false",
                "windows_frontend": "false",
                "ios": "false",
                "ios_swift": "false",
                "macos_native": "false",
                "android": "false",
                "android_app": "false",
                "harmony_app": "false",
                "bindings_sync": "false",
            }
        elif docs_only:
            has_docs_site = matches_any(files, ("apps/docs/",))
            outputs = {
                "docs_only": "true",
                "version_bump_only": "false",
                "release_bump_push": "false",
                "rust_core": "false",
                "desktop": "true" if has_docs_site else "false",
                "docs_site": "true" if has_docs_site else "false",
                "tauri_rust": "false",
                "windows_rust": "false",
                "windows_packaging": "false",
                "windows_frontend": "false",
                "ios": "false",
                "ios_swift": "false",
                "macos_native": "false",
                "android": "false",
                "android_app": "false",
                "harmony_app": "false",
                "bindings_sync": "false",
            }
        elif version_bump_only:
            outputs = {
                "docs_only": "false",
                "version_bump_only": "true",
                "release_bump_push": "false",
                "rust_core": "false",
                "desktop": "true",
                "docs_site": "true",
                "tauri_rust": "false",
                "windows_rust": "false",
                "windows_packaging": "false",
                "windows_frontend": "false",
                "ios": "false",
                "ios_swift": "false",
                "macos_native": "false",
                "android": "false",
                "android_app": "false",
                "harmony_app": "false",
                "bindings_sync": "false",
            }
        else:
            ci_touched = matches_any(
                files,
                (),
                {
                    ".github/workflows/ci.yml",
                    "scripts/ci-detect-changes.py",
                    "scripts/prune-gh-caches.py",
                    "scripts/verify-release-gate.py",
                    "scripts/test-ci-scripts.py",
                },
            )
            rust_core = ci_touched or matches_any(
                files,
                ("crates/",),
                {
                    "Cargo.toml",
                    "Cargo.lock",
                    "scripts/sync-bindings.sh",
                    "scripts/verify-release-artifacts.sh",
                },
            )
            docs_site = matches_any(
                files,
                ("apps/docs/",),
                {"apps/desktop/scripts/build-docs-demo.mjs"},
            )
            desktop = ci_touched or docs_site or matches_any(
                files,
                (
                    "apps/desktop/",
                    "crates/orbit-client-core/",
                    "crates/orbit-protocol/",
                ),
                {
                    "Cargo.toml",
                    "Cargo.lock",
                    "scripts/check-desktop-guards.mjs",
                    "scripts/check-version-sync.mjs",
                },
            )
            tauri_rust = matches_any(
                files,
                ("apps/desktop/src-tauri/",),
                TAURI_RELEASE_COUPLED_FILES,
            )
            windows_packaging = (
                matches_any(
                    files,
                    ("apps/desktop/src-tauri/", "crates/orbit-shim/", "crates/orbit-cli/src/service/")
                    + WINDOWS_RELEASE_COUPLED_PREFIXES,
                    WINDOWS_RELEASE_COUPLED_FILES,
                )
                or any("windows" in f.lower() for f in files)
            )
            windows_rust = ci_touched or windows_packaging or matches_any(
                files,
                ("crates/", "apps/desktop/src-tauri/") + WINDOWS_RELEASE_COUPLED_PREFIXES,
                {"Cargo.toml", "Cargo.lock"} | WINDOWS_RELEASE_COUPLED_FILES,
            )
            windows_frontend = matches_any(
                files,
                ("apps/desktop/src/", "apps/desktop/scripts/"),
                {
                    "apps/desktop/package.json",
                    "apps/desktop/package-lock.json",
                    "scripts/check-desktop-guards.mjs",
                    "scripts/check-windows-guards.mjs",
                },
            )
            ios_swift = matches_any(
                files,
                ("apps/ios/", "apps/apple/"),
                {"scripts/build-apple-xcframework.sh"},
            )
            ios = ci_touched or ios_swift or matches_any(
                files,
                (
                    "crates/orbit-ffi-uniffi/",
                    "crates/orbit-uniffi-bindgen/",
                ),
                {
                    "Cargo.toml",
                    "Cargo.lock",
                    "scripts/sync-bindings.sh",
                    "scripts/gen-mobile-avatars.mjs",
                    "scripts/check-mobile-guards.mjs",
                },
            )
            macos_native = ci_touched or matches_any(
                files,
                (
                    "apps/macos/",
                    "apps/apple/",
                    "crates/orbit-ffi-uniffi/",
                    "crates/orbit-uniffi-bindgen/",
                ),
                {
                    "Cargo.toml",
                    "Cargo.lock",
                    "scripts/sync-bindings.sh",
                    "scripts/build-apple-xcframework.sh",
                    "scripts/build-ghostty-xcframework.sh",
                    "scripts/package-macos-native.sh",
                    "scripts/check-mobile-guards.mjs",
                    ".github/workflows/release.yml",
                },
            )
            android_app = matches_any(
                files,
                ("apps/android/",),
                {
                    "scripts/gen-mobile-avatars.mjs",
                    "scripts/gen-android-lucide-icons.mjs",
                },
            )
            android = ci_touched or android_app or matches_any(
                files,
                (
                    "crates/orbit-ffi-uniffi/",
                    "crates/orbit-uniffi-bindgen/",
                ),
                {
                    "Cargo.toml",
                    "Cargo.lock",
                    "scripts/sync-bindings.sh",
                    "scripts/check-mobile-guards.mjs",
                    "scripts/verify-release-artifacts.sh",
                },
            )
            harmony_app = matches_any(
                files,
                ("apps/harmony/", "crates/orbit-ffi-ohos/"),
                {
                    ".github/workflows/harmony-ci.yml",
                    "scripts/check-ohos-dts-sync.sh",
                    "scripts/check-harmony-dto-contract.mjs",
                    "scripts/check-harmony-i18n.sh",
                    "scripts/gen-harmony-strings.mjs",
                    "scripts/gen-harmony-avatars.mjs",
                    "scripts/gen-harmony-symbol-font.mjs",
                },
            )
            bindings_sync = ci_touched or matches_any(
                files,
                (
                    "crates/orbit-ffi-uniffi/",
                    "crates/orbit-uniffi-bindgen/",
                    "crates/orbit-client-core/",
                    "crates/orbit-protocol/",
                    "apps/apple/Packages/OrbitAppleKit/Sources/OrbitCoreFFI/",
                    "apps/apple/Packages/OrbitAppleKit/Sources/orbit_ffi_uniffiFFI/",
                    "apps/android/app/src/main/java/uniffi/",
                ),
                {"scripts/sync-bindings.sh"},
            )
            outputs = {
                "docs_only": "false",
                "version_bump_only": "false",
                "release_bump_push": "false",
                "rust_core": "true" if rust_core else "false",
                "desktop": "true" if desktop else "false",
                "docs_site": "true" if docs_site else "false",
                "tauri_rust": "true" if tauri_rust else "false",
                "windows_rust": "true" if windows_rust else "false",
                "windows_packaging": "true" if windows_packaging else "false",
                "windows_frontend": "true" if windows_frontend else "false",
                "ios": "true" if ios else "false",
                "ios_swift": "true" if ios_swift else "false",
                "macos_native": "true" if macos_native else "false",
                "android": "true" if android else "false",
                "android_app": "true" if android_app else "false",
                "harmony_app": "true" if harmony_app else "false",
                "bindings_sync": "true" if bindings_sync else "false",
            }

    gh_out = os.environ.get("GITHUB_OUTPUT")
    if gh_out:
        with open(gh_out, "a", encoding="utf-8") as fh:
            for k, v in outputs.items():
                fh.write(f"{k}={v}\n")

    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_path:
        with open(summary_path, "a", encoding="utf-8") as fh:
            fh.write("### CI Change Classification\n\n")
            fh.write(f"- Changed files analyzed: **{len(files)}**\n")
            for k, v in outputs.items():
                fh.write(f"- `{k}`: `{v}`\n")

    print(json.dumps({"file_count": len(files), "outputs": outputs}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
