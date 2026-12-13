# AGENTS.md — Orbit Engineering Constitution & Doc Routing

This file defines Orbit's **non-negotiable architectural invariants, universal engineering discipline, PR-first workflow, and mandatory pre-read routing**. Detailed specifications live in [`docs/README.md`](docs/README.md) and scoped `AGENTS.md` files — keep this root file concise (`<= 140` lines / `8192` bytes).

---

## 1. Architectural Invariants

1. **Single Static Binary**: `orbit` (`crates/orbit-cli`) must stay free of external runtime dependencies (no Node.js / Python) and bundle `daemon`, `shim`, `relay`, `pair`, `doctor`, and all CLI subcommands into one portable executable for Linux (`x86_64`/`aarch64`), macOS (`Apple Silicon`), and Windows.
2. **Zero-Downtime Shim Isolation**: All stateful AI CLI sessions (`agy`, `codex`, `claude`, `pi`, ACP agents) and interactive user PTYs must run inside detached (`setsid`) `orbit shim` processes over `$ORBIT_HOME/shims/*.sock`. Upgrading or restarting `orbit daemon` must never kill running agents.
3. **Multi-Host Fleet First**: Protocol types, `(HostId, CursorSeq)` cursors, connection pools, and UI state in `orbit-client-core` must treat multiple online hosts as first-class. Never hardcode single-host assumptions.
4. **Zero-Knowledge & Loopback-by-Default Security**: The daemon defaults to `127.0.0.1:6868` with persisted `pairing_secret` and strict `Origin` checks. Remote traffic uses `Noise_NKpsk0_25519_ChaChaPoly_SHA256` (`orbit-relay-e2ee/2`); `orbit relay` enforces `--allow-pubkey` / optional `fleet_token` and never handles plaintext. Never pass credentials via process `argv`.
5. **No `unsafe` and No Production `.unwrap()`**: The workspace enforces `unsafe_code = "deny"` and `clippy::unwrap_used = "warn"`. Propagate errors explicitly via `thiserror` / `anyhow`.

---

## 2. Engineering Discipline (Features, Fixes & Refactors)

These rules apply equally when **adding new features, fixing bugs, or refactoring**:

1. **Systemic Parity & Reuse**: Before editing, inspect existing patterns, shared primitives, sibling call sites, parallel views (e.g., Main Stage vs. Subagent/Peer views, side panels, cross-platform clients), and adjacent containers. Reuse or extract shared primitives instead of duplicating logic or patching a single surface in isolation.
2. **Preserve Existing Behavior (Zero Regression)**: Never break existing workflows, defaults, edge cases, protocol/storage compatibility, or error handling to make a new change fit. Never silence, weaken, or delete tests, clippy/typecheck rules, or guard scripts to force green checks.
3. **Root-Cause & Scope Discipline**: Understand the underlying mechanism and contract before modifying code; prefer clean structural designs over surface band-aids. Keep diffs tightly scoped to the requested task and confirm with the user before cross-module refactors or breaking changes outside scope.
4. **Verify Real Behavior, Not Just Compilation**: Pair behavior changes and bug fixes with targeted unit/regression tests covering both the new or fixed path and adjacent invariants. Run the relevant verification commands for every touched area before claiming completion; never present unverified edits as done.

---

## 3. PR-First Git & Release Policy

- **No direct pushes to `main`**: Every change (features, fixes, docs, CI, and release version bumps) must land via a Pull Request to `main` with all required CI checks green.
- **Merge before tagging**: Only tag `v*` releases on commits already merged into `main` with passing CI. Never tag unmerged branches.
- **Workspace isolation**: Use isolated git worktrees for parallel tasks. See [`docs/engineering/release-workflow.md`](docs/engineering/release-workflow.md).

---

## 4. Mandatory Pre-Read Routing

Before editing code or configuration, read the matching authoritative document and the target directory's scoped `AGENTS.md`. Update matching docs and [`docs/README.md`](docs/README.md) in the same PR whenever contracts, design rules, or CI gates change.

| Task Area | Read Before Editing |
| --- | --- |
| Commits, PRs, version bumps, or release tagging | [`docs/engineering/release-workflow.md`](docs/engineering/release-workflow.md) |
| Any UI, layout, token, motion, or interaction change (`apps/`) | [`docs/design/README.md`](docs/design/README.md) + [`docs/design/desktop-design-system.md`](docs/design/desktop-design-system.md) |
| Cross-client FFI / Tauri IPC / WASM / Stage / Sidebar bridge | [`docs/architecture/client-bridge.md`](docs/architecture/client-bridge.md) |
| Daemon, Shim, state SSOT, pagination, or fleet transport | [`docs/architecture/daemon-and-shim.md`](docs/architecture/daemon-and-shim.md) |
| Provider drivers, turn steer, `/btw` engine, task routing, or account slots | [`docs/architecture/providers-and-routing.md`](docs/architecture/providers-and-routing.md) |
| Mission Workspace collaboration, `BOARD.md`, Worktrees, timers | [`docs/architecture/workspace-collab.md`](docs/architecture/workspace-collab.md) |
| Security boundaries, Noise E2EE, Relay auth, Cloud Sync, installers | [`SECURITY.md`](SECURITY.md) + [`docs/architecture/security-architecture.md`](docs/architecture/security-architecture.md) + [`docs/architecture/cloud-sync.md`](docs/architecture/cloud-sync.md) |
| CI / Release workflows, required checks, E2E or Smoke tests | [`docs/engineering/testing-and-ci.md`](docs/engineering/testing-and-ci.md) |
| Self-hosted Relay, macOS notarization, TestFlight, or HarmonyOS signing | [`deploy/README.md`](deploy/README.md) + [`docs/engineering/release-signing.md`](docs/engineering/release-signing.md) |
| Bilingual docs website, landing copy, or showcase assets (`apps/docs/`) | [`apps/docs/README.md`](apps/docs/README.md) + [`docs/engineering/release-workflow.md`](docs/engineering/release-workflow.md) |
| Documentation map or adding/renaming/removing docs | [`docs/README.md`](docs/README.md) |

---

## 5. Common Verification Baseline

```bash
bash scripts/check-docs-index.sh
node scripts/check-version-sync.mjs
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
TMPDIR=/tmp cargo test --workspace -- --test-threads=4
cargo run -p orbit-cli -- doctor
```
