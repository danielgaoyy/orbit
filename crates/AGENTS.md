# `crates/` Engineering Guidelines (Rust Workspace)

Applies to all Rust crates under `crates/*`.

1. **Safety & Error Handling**:
   - The workspace enforces `unsafe_code = "deny"` and `clippy::unwrap_used = "warn"`. Never introduce `.unwrap()`, `.expect()`, panicking indexing, or secret leaks in production paths; propagate errors explicitly with `thiserror` / `anyhow`.
2. **Domain Pre-Read**:
   - **Daemon / Shim / State SSOT / Pagination / Relay**: [`docs/architecture/daemon-and-shim.md`](../docs/architecture/daemon-and-shim.md)
   - **Providers / Turn Steer / `/btw` / Task Routing / Multi-Account**: [`docs/architecture/providers-and-routing.md`](../docs/architecture/providers-and-routing.md)
   - **Mission Workspace / `BOARD.md` / Worktrees / Timers / Handle Aliases**: [`docs/architecture/workspace-collab.md`](../docs/architecture/workspace-collab.md) (all write paths updating `handle` must atomically preserve `orbit.handle_aliases`).
   - **Client Core / FFI / IPC / Cloud Sync**: [`docs/architecture/client-bridge.md`](../docs/architecture/client-bridge.md) and [`docs/architecture/cloud-sync.md`](../docs/architecture/cloud-sync.md).
   - **Crypto / Auth / Sandbox / Supply Chain**: [`SECURITY.md`](../SECURITY.md) and [`docs/architecture/security-architecture.md`](../docs/architecture/security-architecture.md).
3. **Compatibility, Cross-Platform & Contract Sync**:
   - **Wire, Shim & Storage Compatibility**: Keep new `WireMessage` variants, Daemon↔Shim IPC changes, additive JSON fields (`#[serde(default)]`), CLI flags/output, and SQLite schema changes backward-compatible with safe defaults and idempotent migrations so live shims and rolling upgrades never break.
   - **Cross-Platform Portability**: Shared crates compile and run across Linux, macOS, iOS, Android, and HarmonyOS NEXT — gate OS-specific APIs cleanly with `#[cfg(...)]`, preserve remote protocol path compatibility, and preserve lock ordering and async cancellation safety.
   - **Downstream Binding Sync**: When changing `orbit-client-core`, `orbit-ffi-uniffi`, or `orbit-ffi-ohos` contracts, synchronize bindings and run the affected client contract guards (`sync-bindings.sh --check`, `check-thin-ui-guards.mjs`, `check-mobile-guards.mjs`, `check-ohos-dts-sync.sh`, `check-harmony-dto-contract.mjs`) in the same PR.
4. **Regression Tests & Verification Chain** (see [`docs/engineering/testing-and-ci.md`](../docs/engineering/testing-and-ci.md)):
   - Add targeted unit or E2E regression tests for every new feature, edge case, and bug fix; never weaken existing assertions to pass.
   ```bash
   cargo fmt --all -- --check
   cargo clippy --workspace --all-targets -- -D warnings
   TMPDIR=/tmp cargo test -p orbit-cli --test e2e_pitfall_regressions -- --test-threads=4
   TMPDIR=/tmp cargo test --workspace -- --test-threads=4
   ```
