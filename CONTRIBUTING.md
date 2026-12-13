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

1. **Single Static Binary**: `orbit` (`crates/orbit-cli`) stays free of Node.js or Python runtime dependencies.
2. **Shim Process Isolation**: Stateful agents and PTYs run under detached `orbit shim` processes over `$ORBIT_HOME/shims/*.sock`. Restarting `orbit daemon` must never kill active sessions.
3. **Multi-Host Fleet First**: Scope state, cursors, caches, and UI actions by `(host_id, agent_id)` or `host_id` — never add single-host assumptions.
4. **Zero-Knowledge Security Boundary**: `orbit-relay` forwards strictly opaque ciphertext; daemon defaults to loopback with `pairing_secret` and `Origin` checks; secrets never pass via `argv`.
5. **No `unsafe` and No Production `.unwrap()`**: Workspace enforces `unsafe_code = "deny"` and `clippy::unwrap_used = "warn"`. Propagate errors explicitly with `thiserror` / `anyhow`.
6. **Systemic Parity**: Audit sibling call sites and parallel views across clients instead of applying one-off band-aids.

---

## 4. Local Development Setup

### Prerequisites

- **Rust**: Stable toolchain with `rustfmt` and `clippy` (Rust Edition 2024).
- **Desktop (`apps/desktop`)**: Node.js 22+ and npm, plus platform Tauri v2 dependencies (Xcode CLT on macOS, WebKit2GTK 4.1 headers on Linux, MSVC/WebView2 on Windows).
- **Web PWA (`apps/web`)**: `rustup target add wasm32-unknown-unknown` and Node.js 22+.
- **Docs Site (`apps/docs`)**: Node.js 22+ and npm.
- **iOS (`apps/ios`)**: macOS with Xcode and `xcodegen`.
- **Android (`apps/android`)**: JDK 21, Gradle 8.13+, and Android NDK (`ANDROID_NDK_HOME`).
- **HarmonyOS (`apps/harmony`)**: DevEco Studio / HarmonyOS 7 (API 26) SDK.

### Fast Inner Loop (Run What You Touched)

```bash
# Single Rust crate unit tests
cargo test -p orbit-protocol

# Single E2E pitfall test
TMPDIR=/tmp cargo test -p orbit-cli --test e2e_pitfall_regressions pitfall_01

# Desktop frontend typecheck & unit tests
(cd apps/desktop && npx tsc -p tsconfig.app.json --noEmit && npm test)

# Documentation hygiene & links
bash scripts/check-docs-index.sh
```

### Full Pre-PR Verification Commands

```bash
# 1. Docs & version guardrails
bash scripts/check-docs-index.sh
node scripts/check-version-sync.mjs

# 2. Rust formatting, strict Clippy, and workspace tests
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
TMPDIR=/tmp cargo test --workspace -- --test-threads=4
cargo run -p orbit-cli -- doctor

# 3. Desktop frontend build & headless Chrome smoke test
(cd apps/desktop && npm ci && npm test && npm run build && npm run test:smoke)

# 4. Tauri Desktop Rust backend
cargo fmt --manifest-path apps/desktop/src-tauri/Cargo.toml -- --check
cargo clippy --manifest-path apps/desktop/src-tauri/Cargo.toml --all-targets -- -D warnings
cargo test --manifest-path apps/desktop/src-tauri/Cargo.toml

# 5. Web PWA & Docs Site (when modifying web/docs)
(cd apps/web && npm ci && npm run build)
(cd apps/docs && npm ci && npm run build)

# 6. Installer scripts (when modifying deploy/ scripts)
bash -n deploy/install.sh deploy/install-desktop-linux.sh
sh -n deploy/install.sh deploy/install-desktop-linux.sh
```

### Mobile Client Builds

```bash
# iOS (macOS)
./apps/ios/scripts/build-rust-xcframework.sh
cd apps/ios && xcodegen generate

# Android
./apps/android/scripts/build-rust-android.sh
cd apps/android && gradle testDebugUnitTest lintDebug assembleDebug --no-daemon

# HarmonyOS 7+
./apps/harmony/scripts/build-rust-ohos.sh
```

> **Showcase Screenshots**: Refresh the 2× Retina dark/light desktop screenshots (`docs/assets/orbit-desktop-{dark,light}.png`) reproducibly via `node apps/desktop/scripts/capture-showcase-screenshots.mjs`.

---

## 5. Fork & Organization Configuration (`ORBIT_GITHUB_REPO`)

All GitHub release, self-update, and remote installer URLs resolve through `orbit_protocol::configured_github_repo()` (default: `danielgaoyy/orbit`).

- **Rust builds / runtime**: Set `ORBIT_GITHUB_REPO=owner/repo` at compile time or runtime.
- **Installer scripts**: Set `ORBIT_GITHUB_REPO=owner/repo` when running `deploy/install.sh` or `deploy/install-desktop-linux.sh`.

Values are strictly validated against `^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$`.

---

## 6. Pull Request Guidelines

- **PR-First workflow**: Every change lands via Pull Request into `main` with all required CI checks green. Release tags (`v*`) are cut only from merged `main` commits per [`docs/engineering/release-workflow.md`](docs/engineering/release-workflow.md).
- **Keep docs synchronized**: Update affected documents in `docs/` (and `docs/README.md` when adding/renaming docs) in the same PR.
- **Include tests**: Bug fixes should add a regression test; new protocol, crypto, security, or UI logic should include unit tests.
- **Commit conventions**: Use clear, scoped prefixes such as `feat(daemon): ...`, `fix(desktop): ...`, `security(relay): ...`, or `docs: ...`.
- **UI copy & localization**: Keep default Desktop UI copy in restrained English (`apps/desktop/src/lib/i18n/locales/en.ts`) with 100% key and placeholder parity across `zh-CN.ts` and `ja.ts` (`i18n.test.ts`).
