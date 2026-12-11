## Summary

<!-- Briefly describe what this PR changes and why. Link related issues (e.g. Fixes #123). -->

## Areas Affected

- [ ] Rust workspace (`crates/*`)
- [ ] Desktop frontend (`apps/desktop/src`)
- [ ] Desktop Tauri Rust backend (`apps/desktop/src-tauri`)
- [ ] Mobile client (`apps/ios`, `apps/android`, or `apps/harmony`)
- [ ] Deploy scripts / CI / Documentation

## Architecture & Safety Checklist

- [ ] Pre-read the required authoritative domain documentation / Skill per `AGENTS.md` and `docs/INDEX.md` before editing.
- [ ] Synced affected docs and `docs/INDEX.md` in this PR if architecture, wire/FFI/store contracts, design rules, or CI jobs changed (and verified `bash scripts/check-docs-index.sh`).
- [ ] Respects `AGENTS.md` redlines: single static binary, shim process isolation, multi-host fleet compatibility, and zero-knowledge E2EE boundaries.
- [ ] No `unsafe` code (`unsafe_code = "deny"`) and no new `.unwrap()` calls in production Rust paths.
- [ ] No secrets or credentials passed via process `argv` or logged in plaintext.
- [ ] If Desktop UI copy changed, kept `en`, `zh-CN`, and `ja` i18n catalogs in sync.
- [ ] If this is a release PR (`chore(release): prepare vX.Y.Z`), followed `docs/engineering/git-pr-release-workflow.md` (PR merges to `main` cleanly before any `v*` tag is created).

## Verification

<!-- Check all verifications run locally and summarize any platform-specific notes. -->

- [ ] `cargo fmt --all -- --check` and `cargo fmt --manifest-path apps/desktop/src-tauri/Cargo.toml -- --check`
- [ ] `node scripts/check-version-sync.mjs && node scripts/check-desktop-guards.mjs && node scripts/check-mobile-guards.mjs`
- [ ] `bash scripts/check-ohos-dts-sync.sh` and `bash scripts/sync-bindings.sh --check` (when FFI/Core/DTO changed)
- [ ] `cargo clippy --workspace --all-targets -- -D warnings`
- [ ] `cargo test --workspace` (or targeted crate tests for scoped changes)
- [ ] Desktop: `npm test` (covers all `src/**/*.test.ts`), `npm run build`, `npm run test:smoke`
- [ ] Tauri Rust: `cargo clippy --manifest-path apps/desktop/src-tauri/Cargo.toml --all-targets -- -D warnings` & `cargo test --manifest-path apps/desktop/src-tauri/Cargo.toml`
- [ ] Installer & release verification scripts: `bash -n deploy/install.sh deploy/install-desktop-linux.sh scripts/verify-release-artifacts.sh && sh -n deploy/install.sh deploy/install-desktop-linux.sh`
