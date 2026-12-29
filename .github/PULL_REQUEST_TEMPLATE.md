## Summary

<!-- Briefly describe what this PR changes and why. Link related issues (e.g. Fixes #123). -->

## Areas Affected

- [ ] Rust workspace (`crates/*`)
- [ ] macOS Desktop app (`apps/macos`, `apps/apple`)
- [ ] Mobile client (`apps/ios`, `apps/android`, or `apps/harmony`)
- [ ] Documentation / Website (`docs/`, `apps/docs/`)
- [ ] Deploy scripts / CI (`.github/`, `deploy/`, `scripts/`)

## Architecture, Safety & AI Disclosure

- [ ] Preserves core invariants in `AGENTS.md` (single static binary, shim process isolation, multi-host fleet compatibility, zero-knowledge E2EE boundaries).
- [ ] No `unsafe` code (`unsafe_code = "deny"`) and no new `.unwrap()` calls in production Rust paths.
- [ ] No secrets or credentials passed via process `argv` or logged in plaintext.
- [ ] Updated affected docs in `docs/` (and `docs/README.md` if adding/renaming docs) when contracts, design rules, or CI jobs changed.
- [ ] If UI copy changed, kept `en`, `zh-CN`, and `ja` i18n catalogs in sync.
- [ ] **AI assistance**: If non-trivial code or tests were AI-assisted, I have disclosed the tools used above, understand every line changed, and verified the behavior locally (see `CONTRIBUTING.md`).
- [ ] If this is a release PR (`chore(release): prepare vX.Y.Z`), followed `docs/engineering/release-workflow.md`.

## Verification

<!-- Check all verifications relevant to your changes. Platform-specific builds are only needed when touching that platform. -->

### Core Checks (run what applies)
- [ ] `bash scripts/check-docs-index.sh`
- [ ] `cargo fmt --all -- --check && cargo clippy --workspace --all-targets -- -D warnings`
- [ ] `TMPDIR=/tmp cargo test --workspace -- --test-threads=4` (or targeted crate tests)
- [ ] Docs & Showcase: `(cd apps/docs && npm ci && npm run build)`

### Platform / Contract Checks (only if modifying those areas)
- [ ] Apple Shared / macOS: `swift test --package-path apps/apple/Packages/OrbitAppleKit`
- [ ] FFI / Bindings: `bash scripts/sync-bindings.sh --check` and `bash scripts/check-ohos-dts-sync.sh`
- [ ] Guardrails / Version Sync: `node scripts/check-version-sync.mjs && node scripts/check-mobile-guards.mjs && node scripts/check-thin-ui-guards.mjs`
- [ ] Installer scripts: `bash -n deploy/install.sh && sh -n deploy/install.sh`
