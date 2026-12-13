# `.github/` Engineering Guidelines (CI, Release & PR Governance)

Before modifying `.github/workflows/*.yml` or `.github/PULL_REQUEST_TEMPLATE.md`, read:
- [`docs/engineering/testing-and-ci.md`](../docs/engineering/testing-and-ci.md)
- [`docs/engineering/release-workflow.md`](../docs/engineering/release-workflow.md)

## Hard Constraints

1. **Required Status Check Lockstep**:
   - Branch protection on `main` strictly requires these 6 exact CI check names:
     - `Rust Format, Clippy & Unit Tests`
     - `E2E (Pitfall Regressions)`
     - `E2E (Relay E2EE & Isolation)`
     - `E2E (Orchestration & Fleet Mesh)`
     - `E2E (Workspace Sync & Worktree)`
     - `Desktop Frontend Typecheck & Build`
   - Never rename, split, or remove these check names without updating repository branch protection rules in lockstep, or pull requests will be permanently blocked.
2. **Never Weaken CI or Release Gates**:
   - Keep the full contract-guard suite inside `rust-quality-and-unit` and `release.yml`: `check-docs-index.sh`, `check-version-sync.mjs`, `check-desktop-guards.mjs`, `check-mobile-guards.mjs`, `sync-bindings.sh --check`, and the HarmonyOS/mobile generated-asset checks (`check-ohos-dts-sync.sh`, `check-harmony-dto-contract.mjs`, `gen-*-*.mjs --check`, `check-harmony-i18n.sh`).
   - Keep `needs:` dependencies in `release.yml`'s `publish-github-release` job covering `rust-quality-and-unit`, `e2e-regression-matrix`, `desktop-frontend-quality`, and all platform build jobs.
3. **Keep PR Template & Change Detection Synchronized**:
   - Reflect any new mandatory verification step in [`.github/PULL_REQUEST_TEMPLATE.md`](PULL_REQUEST_TEMPLATE.md), and keep `scripts/ci-detect-changes.py` path filters aligned whenever new top-level packages or release-coupled files are added.
