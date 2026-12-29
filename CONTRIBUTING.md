# Contributing to Orbit

Thank you for your interest in contributing to Orbit! Whether you are fixing a bug, adding an ACP agent integration, improving documentation, or refining cross-platform UX, this guide helps you get productive quickly.

By participating in this repository, you agree to abide by the [Code of Conduct](CODE_OF_CONDUCT.md). For security vulnerabilities, please follow [SECURITY.md](SECURITY.md) privately rather than opening a public issue. For general usage questions, see [`.github/SUPPORT.md`](.github/SUPPORT.md).

---

## 1. How You Can Help

- **Welcome anytime (no prior discussion needed)**:
  - Bug fixes with a minimal regression test.
  - Documentation, localization (`en` / `zh-CN` / `ja`), and example plugin improvements.
  - Adding or fixing ACP provider catalog entries and readiness checks.
  - Small, well-scoped performance or accessibility improvements.
- **Discuss first before writing code**:
  - New wire protocol RPCs, SQLite schema migrations, or cross-platform FFI additions.
  - Large architectural refactors, new workspace dependencies, or changes to security/sandbox boundaries.
  - Open an Issue or GitHub Discussion first so we align on design before you invest time.

Before diving into code, read [`ARCHITECTURE.md`](ARCHITECTURE.md) (5-minute mental map and "Where to Start" table) and [`docs/README.md`](docs/README.md) for the authoritative contract covering your area.

---

## 2. AI-Assisted Contributions Policy

Orbit is built for AI-assisted engineering, and responsible AI assistance (including using Orbit itself) is welcome — under three strict rules:

1. **Human accountability**: You are 100% responsible for every line you submit — its correctness, edge cases, security implications, and license compliance. Do not submit code you cannot explain and defend in review.
2. **Disclose non-trivial AI assistance**: Note in your PR description if substantial code or tests were AI-assisted, and confirm you reviewed and verified them locally.
3. **Keep PRs focused and reviewable**: Large, unreviewed, multi-concern AI-generated PRs will be closed without review. Small, self-contained PRs with targeted regression tests get reviewed and merged fastest.

---

## 3. Architecture Redlines

Every contribution must preserve the invariants in [`AGENTS.md`](AGENTS.md) and [`ARCHITECTURE.md`](ARCHITECTURE.md):

1. **Single Static Binary**: `orbit` (`crates/orbit-cli`) stays free of Node.js or Python runtime dependencies across Linux (`x86_64`/`aarch64`) and macOS (`Apple Silicon`).
2. **Shim Process Isolation**: Stateful agents and PTYs run under detached `orbit shim` processes over `$ORBIT_HOME/shims/*.sock`. Restarting `orbit daemon` must never kill active sessions.
3. **Multi-Host Fleet First**: Scope state, cursors, caches, and UI actions by `(host_id, agent_id)` or `host_id` — never add single-host assumptions.
4. **Zero-Knowledge Security Boundary**: `orbit-relay` forwards strictly opaque ciphertext; daemon defaults to loopback with `pairing_secret` and `Origin` checks; secrets never pass via `argv`.
5. **No `unsafe` and No Production `.unwrap()`**: Workspace enforces `unsafe_code = "deny"` and `clippy::unwrap_used = "warn"`. Propagate errors explicitly with `thiserror` / `anyhow`.
6. **Systemic Parity**: Audit sibling call sites and parallel views across clients instead of applying one-off band-aids.

---

## 4. Local Development Setup

### Prerequisites

- **Rust**: Stable toolchain with `rustfmt` and `clippy` (Rust Edition 2024).
- **macOS Desktop (`apps/macos`) & iOS (`apps/ios`)**: macOS (Apple Silicon) with Xcode and `xcodegen`.
- **Docs Site & Shared Asset Scripts (`apps/docs`, `scripts/`)**: Node.js 22+ and npm.
- **Android (`apps/android`)**: JDK 21, Gradle 8.13+, and Android NDK (`ANDROID_NDK_HOME`).
- **HarmonyOS (`apps/harmony`)**: DevEco Studio / HarmonyOS NEXT 7 (API 26) SDK.

### Fast Inner Loop (Run What You Touched)

```bash
# Single Rust crate unit tests
cargo test -p orbit-protocol

# Single E2E pitfall test
TMPDIR=/tmp cargo test -p orbit-cli --test e2e_pitfall_regressions pitfall_01

# Apple shared logic & design SwiftPM unit tests (fresh-clone safe)
swift test --package-path apps/apple/Packages/OrbitAppleKit

# Documentation hygiene, version sync & Thin-UI guards
bash scripts/check-docs-index.sh
node scripts/check-version-sync.mjs
node scripts/check-thin-ui-guards.mjs
```

### Full Pre-PR Verification Commands

```bash
# 1. Docs, version & cross-platform guardrails
bash scripts/check-docs-index.sh
node scripts/check-version-sync.mjs
node scripts/check-mobile-guards.mjs
node scripts/check-thin-ui-guards.mjs

# 2. Rust formatting, strict Clippy, and workspace tests
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
TMPDIR=/tmp cargo test --workspace -- --test-threads=4
cargo run -p orbit-cli -- doctor

# 3. Docs Site & Showcase Demo (when modifying docs or showcase)
(cd apps/docs && npm ci && npm run build)

# 4. Installer script syntax (when modifying deploy/install.sh)
bash -n deploy/install.sh
sh -n deploy/install.sh
```

### Native Desktop & Mobile Client Builds

```bash
# macOS Desktop (Apple Silicon, macOS 14+)
./scripts/build-apple-xcframework.sh --platform macos
cd apps/macos && xcodegen generate

# iOS (macOS)
./apps/ios/scripts/build-rust-xcframework.sh
cd apps/ios && xcodegen generate

# Android
./apps/android/scripts/build-rust-android.sh
cd apps/android && gradle testDebugUnitTest lintDebug assembleDebug --no-daemon

# HarmonyOS NEXT 7+
./apps/harmony/scripts/build-rust-ohos.sh
```

---

## 5. Fork & Organization Configuration (`ORBIT_GITHUB_REPO`)

All GitHub release, self-update, and remote installer URLs resolve through `orbit_protocol::configured_github_repo()` (default: `danielgaoyy/orbit`).

- **Rust builds / runtime**: Set `ORBIT_GITHUB_REPO=owner/repo` at compile time or runtime.
- **Installer script**: Set `ORBIT_GITHUB_REPO=owner/repo` when running `deploy/install.sh`.

Values are strictly validated against `^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$`.

---

## 6. Pull Request Guidelines

- **PR-First workflow**: Every change lands via Pull Request into `main` with all required CI checks green. Release tags (`v*`) are cut only from merged `main` commits per [`docs/engineering/release-workflow.md`](docs/engineering/release-workflow.md).
- **Keep docs synchronized**: Update affected documents in `docs/` (and `docs/README.md` when adding/renaming docs) in the same PR.
- **Include tests**: Bug fixes should add a regression test; new protocol, crypto, security, or UI logic should include unit tests.
- **Commit conventions**: Use clear, scoped prefixes such as `feat(daemon): ...`, `fix(macos): ...`, `security(relay): ...`, or `docs: ...`.
- **UI copy & localization**: Keep canonical UI copy in restrained English (`assets/i18n/locales/en.ts`) with 100% key and placeholder parity across `zh-CN.ts` and `ja.ts` (`node scripts/check-shared-assets.mjs --check` and `node scripts/gen-harmony-strings.mjs --check`).
