# Git, PR & Release Workflow (PR-First Policy)

This document defines the mandatory code-integration and release process for Orbit. All contributors, maintainers, and AI coding assistants must follow it.

---

## 1. Core Rules

1. **No Direct Pushes to `main`**:
   - Every change — features, bug fixes, documentation, CI updates, and release version bumps (`chore(release): prepare vX.Y.Z`) — must be developed on an isolated branch (or git worktree) and merged via a Pull Request into `main`.
   - Branch protection enforces zero bypass on `main` (including administrators).
2. **Merge to `main` Before Tagging Releases**:
   - Never tag `v*` on an unmerged branch.
   - Only create and push an annotated tag (`git tag -a vX.Y.Z -m "Release vX.Y.Z"`) on the merged `chore(release): prepare vX.Y.Z` commit on `main` after all CI gates pass.
3. **Required CI Status Checks**:
   - Branch protection on `main` requires all 6 checks to pass before merge:
     - `Rust Format, Clippy & Unit Tests`
     - `E2E (Pitfall Regressions)`
     - `E2E (Relay E2EE & Isolation)`
     - `E2E (Orchestration & Fleet Mesh)`
     - `E2E (Workspace Sync & Worktree)`
     - `Desktop Frontend Typecheck & Build`
   - Release tags (`refs/tags/v*`) are protected against unauthorized creation, force-push, and deletion.

---

## 2. Standard Pull Request Flow

1. **Create an isolated branch or worktree**:
   ```bash
   git fetch origin --tags
   # Standard branch:
   git checkout -b feat/your-topic origin/main
   # Isolated worktree (recommended for parallel work):
   git worktree add ../orbit-your-topic -b feat/your-topic origin/main
   ```
2. **Read & sync docs**: Check the routing table in [`AGENTS.md`](../../AGENTS.md) and [`docs/README.md`](../README.md) before editing; update affected docs in the same PR when architecture, contracts, design rules, or CI jobs change.
3. **Verify locally**: Run the checks covering your change (`bash scripts/check-docs-index.sh`, Rust `fmt`/`clippy`/`test`, Desktop `tsc`/`test`/`build`/`test:smoke`, mobile builds as applicable).
4. **Open and merge the PR**: Push your branch, open a PR following [`.github/PULL_REQUEST_TEMPLATE.md`](../../.github/PULL_REQUEST_TEMPLATE.md), wait for all required CI checks to turn green, merge into `main`, and remove the temporary branch/worktree.

---

## 3. Release Checklist (Two-Stage Gate)

### Stage A — Bump All 18 Version Files via Pull Request

1. Branch off latest `origin/main`: `git checkout -b chore/release-vX.Y.Z origin/main`.
2. Run the atomic version-bump script (updates all 18 files, refreshes lockfiles, computes Android/HarmonyOS/iOS/macOS integer build codes as `MAJOR * 1_000_000 + MINOR * 1000 + PATCH`, and runs `node scripts/check-version-sync.mjs`):
   ```bash
   node scripts/bump-version.mjs X.Y.Z
   ```
   Synchronized files verified by `scripts/check-version-sync.mjs`:
   - `Cargo.toml` (`[workspace.package].version`) & `Cargo.lock`
   - `apps/desktop/package.json` & `apps/desktop/package-lock.json`
   - `apps/docs/package.json`, `apps/docs/package-lock.json` & `apps/docs/src/data/landing-copy.ts` (`ORBIT_VERSION`, `ORBIT_VERSION_SHORT`)
   - `apps/desktop/src-tauri/Cargo.toml`, `apps/desktop/src-tauri/Cargo.lock` & `apps/desktop/src-tauri/tauri.conf.json`
   - `apps/desktop/src/components/settings/general-section.tsx` (fallback display version)
   - `apps/desktop/src/lib/ipc/client.ts` (`getAppVersion` fallback)
   - `apps/desktop/scripts/smoke-render.mjs` (mock version strings)
   - `apps/android/app/build.gradle.kts` (`versionCode` & `versionName`)
   - `apps/harmony/AppScope/app.json5` (`versionCode` & `versionName`)
   - `apps/ios/project.yml` (`MARKETING_VERSION` & `CURRENT_PROJECT_VERSION`) & `apps/ios/Sources/Store/OrbitIosStore.swift` (`appShortVersion` fallback)
   - `apps/macos/project.yml` (`MARKETING_VERSION` & `CURRENT_PROJECT_VERSION`)
3. Update [`CHANGELOG.md`](../../CHANGELOG.md) if shipping notable release highlights.
4. Commit `chore(release): prepare vX.Y.Z`, push, open a PR to `main`, wait for CI to pass, and merge.

### Stage B — Tag the Merged `main` Commit

1. Fetch latest `origin/main` and verify HEAD is the merged `chore(release): prepare vX.Y.Z` commit.
2. Create and push the annotated tag:
   ```bash
   git fetch origin
   git checkout --detach origin/main
   git tag -a vX.Y.Z -m "Release vX.Y.Z"
   git push origin vX.Y.Z
   ```
3. Monitor [`.github/workflows/release.yml`](../../.github/workflows/release.yml) through asset verification and `SHA256SUMS.txt` publication. All three Apple artifacts build in parallel across three `macos-latest` (Xcode 26) jobs (`build-macos-native`, `build-macos-tauri`, and `build-ios-release`) alongside Linux, Windows, Android, and HarmonyOS. When Apple TestFlight secrets are configured, `build-ios-release` reuses its already-built iOS `OrbitCoreFFI.xcframework` to cloud-sign and upload to TestFlight in the same job (no extra runner); [`.github/workflows/testflight.yml`](../../.github/workflows/testflight.yml) remains available for manual `workflow_dispatch` uploads. See [`release-signing.md`](release-signing.md) for optional signing credentials.
4. **Dual-Track macOS Release & Cutover Sequencing** (see [`apple-native-client-rfc.md`](../architecture/apple-native-client-rfc.md)):
   - Every `v*` release publishes **both** `Orbit-macOS-AppleSilicon.dmg` (Tauri v2, `dev.orbit.desktop`, macOS 11+, carrying the Bridge `LSMinimumSystemVersion >= 14.0` + Team-ID pin gate via `build-macos-tauri`) and `Orbit-macOS-Native-AppleSilicon.dmg` (Native AppKit/SwiftUI, `dev.orbit.desktop.beta`, macOS 14+, isolated `~/.orbit/macos-client.sqlite` via `build-macos-native`) in parallel.
   - Once Developer ID Provisioning Profiles and Sparkle 2 EdDSA keys are ready and at least one Bridge Tauri release has shipped, `build-macos-tauri` can be retired and `build-macos-native` switched to [`scripts/package-macos-native.sh`](../../scripts/package-macos-native.sh) (`--channel ga`).

---

## 4. Incident Rollback & Yank Policy

If a published release exhibits a blocking defect (such as a startup crash):

1. Mark the GitHub Release as **Pre-release** and prepend a `Yanked / Do Not Use` notice to its title and release notes (**never delete or reuse the original Git tag**).
2. Fix the root cause on a new branch alongside a minimal regression test (E2E or Chrome CDP Smoke), merge via PR to `main`, and ship `vX.Y.(Z+1)` following Stages A & B.
