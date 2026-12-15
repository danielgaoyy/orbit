## Summary

<!-- Briefly describe what this PR changes and why. Link related issues (e.g. Fixes #123). -->

## Areas Affected

- [ ] Rust workspace (`crates/*`)
- [ ] Desktop app (`apps/desktop`)
- [ ] Web WASM PWA (`apps/web`)
- [ ] Mobile client (`apps/ios`, `apps/android`, or `apps/harmony`)
- [ ] Documentation / Website (`docs/`, `apps/docs/`)
- [ ] Deploy scripts / CI (`.github/`, `deploy/`, `scripts/`)

## Architecture, Safety & AI Disclosure

- [ ] Preserves core invariants in `AGENTS.md` (single static binary, shim process isolation, multi-host fleet compatibility, zero-knowledge E2EE boundaries).
- [ ] No `unsafe` code (`unsafe_code = "deny"`) and no new `.unwrap()` calls in production Rust paths.
- [ ] No secrets or credentials passed via process `argv` or logged in plaintext.
- [ ] Updated affected docs in `docs/` (and `docs/README.md` if adding/renaming docs) when contracts, design rules, or CI jobs changed.
- [ ] If Desktop UI copy changed, kept `en`, `zh-CN`, and `ja` i18n catalogs in sync.
- [ ] **AI assistance**: If non-trivial code or tests were AI-assisted, I have disclosed the tools used above, understand every line changed, and verified the behavior locally (see `CONTRIBUTING.md`).
- [ ] If this is a release PR (`chore(release): prepare vX.Y.Z`), followed `docs/engineering/release-workflow.md`.

## Verification

<!-- Check all verifications relevant to your changes. Platform-specific builds are only needed when touching that platform. -->

### Core Checks (run what applies)
- [ ] `bash scripts/check-docs-index.sh`
- [ ] `cargo fmt --all -- --check && cargo clippy --workspace --all-targets -- -D warnings`
- [ ] `TMPDIR=/tmp cargo test --workspace -- --test-threads=4` (or targeted crate tests)
- [ ] Desktop: `(cd apps/desktop && npm test && npm run build && npm run test:smoke)`

### Platform / Contract Checks (only if modifying those areas)
- [ ] Tauri Rust: `cargo fmt / clippy / test --manifest-path apps/desktop/src-tauri/Cargo.toml`
- [ ] FFI / Bindings: `bash scripts/sync-bindings.sh --check` and `bash scripts/check-ohos-dts-sync.sh`
- [ ] Guardrails / Version Sync: `node scripts/check-version-sync.mjs && node scripts/check-desktop-guards.mjs && node scripts/check-windows-guards.mjs && node scripts/check-mobile-guards.mjs`
- [ ] Installer scripts: `bash -n deploy/install.sh deploy/install-desktop-linux.sh && sh -n deploy/install.sh deploy/install-desktop-linux.sh && bash scripts/verify-release-artifacts.sh install-ps1 deploy/install.ps1 scripts/windows-sign.ps1 scripts/windows-release-smoke.ps1`
