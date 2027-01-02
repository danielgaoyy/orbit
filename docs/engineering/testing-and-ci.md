# Testing Strategy, E2E Regressions & CI/Release Pipelines

This document describes Orbit's local verification suite, end-to-end regression coverage, headless Chrome smoke tests, mobile test gates, and GitHub Actions CI/Release architecture.

---

## 1. CI & Release Parallel Pipeline Architecture

[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml), [`.github/workflows/release.yml`](../../.github/workflows/release.yml), [`.github/workflows/harmony-ci.yml`](../../.github/workflows/harmony-ci.yml), [`.github/workflows/testflight.yml`](../../.github/workflows/testflight.yml), and [`.github/workflows/nightly.yml`](../../.github/workflows/nightly.yml) combine change-scoped triggers, fast linking, parallel E2E sharding, and real artifact smoke verification:

### Pull Request & Push CI (`ci.yml`)

1. **`detect-changes` (`scripts/ci-detect-changes.py`) & Concurrency**:
   - Classifies changed paths into `docs_only`, `version_bump_only`, `release_bump_push`, `rust_core`, `desktop`, `docs_site`, `tauri_rust`, `windows_rust`, `windows_packaging`, `windows_frontend`, `ios`, `ios_swift`, `macos_native`, `android`, `android_app`, `harmony_app`, and `bindings_sync` (running all full-matrix outputs on non-release `main` pushes while scoping PR builds to touched surfaces).
   - Edits to Windows/release-coupled files (`.github/workflows/release.yml`, `apps/desktop/src-tauri/**`, `scripts/verify-release-artifacts.sh`, `scripts/windows-*.ps1`, `scripts/check-windows-guards.mjs`, and `deploy/install.ps1`) set `windows_packaging = true` (and `tauri_rust = true` for shared Tauri config), edits to `apps/desktop/src/**` or `apps/desktop/scripts/**` set `windows_frontend = true` so native Windows Node tests run, and `tauri.conf.json` is line-diff-verified in `SENSITIVE_VERSION_FILES` so only pure `"version"` edits can short-circuit.
   - Concurrency cancels superseded runs only on `pull_request` events (`cancel-in-progress: ${{ github.event_name == 'pull_request' }}`). Pushes to `main` use per-SHA concurrency groups so an immediately following `chore(release):` bump never cancels an in-flight Windows or macOS CI run from the preceding feature commit.
   - All 6 required checks always report green while short-circuiting redundant compilation on `docs_only` or pure 18-file `version_bump_only` PRs (allowing accompanying `CHANGELOG.md` release notes while verifying line-level diffs on code/manifest files to prevent smuggled edits). Heavy cross-platform jobs run only when their paths are touched.
2. **`rust-quality-and-unit` (`Rust Format, Clippy & Unit Tests`)**:
   - **Fast static & contract gates (< 15 s)**: installer/release shell syntax (`bash -n` / `sh -n`), PowerShell AST & 5.1 compatibility checks (`verify-release-artifacts.sh install-ps1`), docs index & link hygiene (`bash scripts/check-docs-index.sh`), CI helper script syntax & unit tests (`scripts/test-ci-scripts.py`), 18-file version sync (`node scripts/check-version-sync.mjs`), Desktop IPC parity & React `#185` selector guards (`node scripts/check-desktop-guards.mjs`), Windows parity/packaging/gate guards (`node scripts/check-windows-guards.mjs`), mobile platform guards (`node scripts/check-mobile-guards.mjs`), Thin-UI Rust-core convergence & 3-bridge parity guards (`node scripts/check-thin-ui-guards.mjs`), HarmonyOS N-API/DTO/i18n/avatar checks, and Android Lucide icon/avatar checks.
   - **Fast Rust toolchain**: Uses `debug = 0` on Dev/Test CI jobs, `clang` + `mold` on Linux, unified `--features orbit-ffi-uniffi/desktop-ffi` Cargo graph across `cargo clippy` and `cargo-nextest` (`--workspace --lib --bins --test pr6_real_daemon_paths --test-threads=4`), and runs `bash scripts/sync-bindings.sh --check` whenever FFI/core files change.
3. **`e2e-regression-matrix`** (4 parallel shards sharing `Swatinem/rust-cache@v2` + `mold` + `cargo-nextest`, `TMPDIR=/tmp ... --test-threads=4`, identical across `ci.yml` and `release.yml`):
   - `Pitfall Regressions`: `-p orbit-cli --test e2e_pitfall_regressions`
   - `Relay E2EE & Isolation`: `-p orbit-cli --test e2e_relay_and_pty --test e2e_multi_user_isolation --test e2e_browser_noise`
   - `Orchestration & Fleet Mesh`: `-p orbit-cli --test e2e_orchestration --test e2e_scoped_mesh --test e2e_voice --test e2e_routing_and_failover`
   - `Workspace Sync & Worktree`: `-p orbit-cli --test e2e_workspace_sync_and_worktree`
4. **Cross-Platform Build & Smoke Jobs** (each bounded by `timeout-minutes`):
   - `desktop-frontend-build` (`Desktop Frontend Typecheck & Build`): `npm test` (all `src/**/*.test.ts`), `npm run build`, `npm run test:smoke`, plus `build-docs-demo.mjs` and `apps/docs` Astro Starlight static build whenever `docs_site == 'true'`.
   - `apple-macos-ci` (`Apple macOS CI (Native & Tauri)`) & `apple-ios-ci` (`Apple iOS CI (Simulator & Release Guard)`): **2 parallel `macos-latest` Apple jobs** (selecting preinstalled Xcode 26 with macOS 26 / iOS 26 SDKs on the primary instant-acquisition arm64 pool; both start at `t = 0` in parallel after `detect-changes`; `debug = 0`, `CARGO_PROFILE_CI_SIM_OPT_LEVEL = 0`, `--skip-bindgen`, `COMPILER_INDEX_STORE_ENABLE=NO`, `SWIFT_ENABLE_EXPLICIT_MODULES=NO`, `cache-on-failure: true`). `apple-macos-ci` runs `apps/desktop/src-tauri` checks (`tauri_rust`), `OrbitAppleKit` SwiftPM unit tests, and macOS `OrbitCoreFFI.xcframework` (`--platform macos --profile ci-sim --skip-bindgen`) + `OrbitMacTests` (`macos_native`). `apple-ios-ci` compiles `OrbitCoreFFI.xcframework` (`--sim-only --profile ci-sim --skip-bindgen`) first so `rustc` gets 100% of runner vCPUs, overlaps `xcrun simctl boot` in the background with `xcodebuild build-for-testing`, runs `test-without-building` (`OrbitMobileLogicTests`) + 8-mode launch smoke, shuts down the Simulator, and verifies the Release arm64 Swift Mach-O weak-capture guard (`check-ios-release-binary.py` when `ios_swift == 'true'`) reusing `SimDerivedData` and the Simulator XCFramework with zero duplicate Rust compilation.
   - `windows-rust-and-desktop-check` (`Windows Rust Check, Tests & Tauri Desktop Build`): always reports a status check via step-level short-circuiting. Shares `CARGO_TARGET_DIR` between the workspace and `apps/desktop/src-tauri`, uses `debug = 0` + `lld-link` + `cargo-nextest`, runs fast workspace & `src-tauri` `--lib --bins` clippy + targeted Windows unit tests on general Rust PRs (`windows_packaging != 'true'`), runs native Windows Node `npm test` when `windows_frontend == 'true'`, and runs the full `--all-targets` workspace/Tauri suite, `e2e_pitfall_regressions`, Windows release-profile Tauri compilation (`cargo check --manifest-path apps/desktop/src-tauri/Cargo.toml --release`), and unsigned Tauri NSIS/MSI packaging validation (`npx tauri bundle --debug --bundles nsis,msi` + `verify-release-artifacts.sh windows-installer`) whenever `windows_packaging == 'true'`.
   - `android-build-check` (Ubuntu): builds `arm64-v8a` JNI (`--arm64-only --profile ci-sim --skip-bindgen`) on PRs (with read-only Gradle caches to avoid repo cache bloat) and dual-ABI release JNI (`--skip-bindgen`) on `main`, verifies 16 KB ELF page alignment (`verify-release-artifacts.sh elf-16k`), and runs `testDebugUnitTest`, `assembleDebug`, plus `lintDebug` when `android_app == 'true'`.

### Release, TestFlight & Nightly (`release.yml`, `testflight.yml`, `nightly.yml`)

- **Fully parallel cross-platform release jobs & fail-closed CI gate**: `release.yml` runs `verify-release-gate` (`scripts/verify-release-gate.py`) first to verify static guards, `--tag` version sync, and whether the latest non-`chore(release):` ancestor commit on `main` already passed all 6 required checks in `ci.yml` — accepting either a green `push` run on `main` or a green `pull_request` run from the merged PR targeting `main` whose PR head commit shares the **exact same Git tree SHA** as the merge commit (failing closed to full Rust unit/4-shard E2E/Desktop suites on any missing, skipped, red, tree-mismatched, or non-tag run). Platform builds fan out in parallel at `t = 0`:
  - **Apple (3 parallel `macos-latest` runners selecting preinstalled Xcode 26, `timeout-minutes: 45` each)**:
    - `build-macos-native` (`orbit-rel-macos-native`): builds `orbit-ffi-uniffi` (`--features orbit-ffi-uniffi/desktop-ffi`) + `orbit-cli` sequentially in one `CARGO_TARGET_DIR`, assembles the headerless macOS XCFramework (`--skip-rust --skip-bindgen`), and packages/signs/notarizes `Orbit-macOS-Native-AppleSilicon.dmg` + `orbit-cli-macos-arm64` via `scripts/package-macos-native.sh` (with `COMPILER_INDEX_STORE_ENABLE=NO SWIFT_ENABLE_EXPLICIT_MODULES=NO`).
    - `build-macos-tauri` (`orbit-rel-macos-tauri`): builds `orbit-cli` sidecar and `Orbit-macOS-AppleSilicon.dmg` (Tauri v2) in a shared `CARGO_TARGET_DIR` (aligned `codegen-units = 16` prevents recompiling shared deps) with Developer ID signing + notarization.
    - `build-ios-release` (`orbit-rel-ios`): builds `aarch64-apple-ios` `OrbitCoreFFI.xcframework` (`--skip-rust --skip-bindgen`), compiles `OrbitMobile` Release IPA (`COMPILER_INDEX_STORE_ENABLE=NO SWIFT_ENABLE_EXPLICIT_MODULES=NO`), verifies the Release Mach-O weak-capture guard, uploads `Orbit-iOS-sideload.ipa`, and optionally cloud-signs/uploads to TestFlight when Apple TestFlight secrets are configured.
  - **Linux (`build-linux`, 2 jobs, `orbit-rel-linux-{x64,arm64}`)**: combines static `musl` CLI + `gnu` Tauri `.deb` packaging per arch (`x64`/`arm64`) in a shared `CARGO_TARGET_DIR` with warm main-branch caches.
  - **Windows (`build-windows`, 2 jobs, `orbit-rel-windows-{x64,arm64}`)**: combines `orbit-cli` + `orbit-desktop` + MSI/NSIS bundling and optional Authenticode signing (`scripts/windows-sign.ps1`) per arch (`x64`/`arm64`) in a shared `CARGO_TARGET_DIR`, followed by `windows-release-smoke`.
  - **Android (`build-android-apk`, 1 job)**: builds `arm64-v8a` JNI (`--arm64-only --skip-bindgen`) reusing `orbit-rust-android` and runs `gradle assembleRelease --no-daemon --build-cache --parallel`.
  - **HarmonyOS (`build-harmony`, 1 job)**: downloads the HarmonyOS SDK once, builds both `arm64-v8a` & `x86_64` `.so` libraries reusing `orbit-rust-ohos-ci`, and assembles/verifies `Orbit-HarmonyOS.hap`.
  - `publish-github-release` requires every build and smoke job (`build-linux`, `build-macos-native`, `build-macos-tauri`, `build-ios-release`, `build-windows`, `windows-release-smoke`, `build-android-apk`, `build-harmony`) to succeed, and allows skipped test jobs only when `verify-release-gate.outputs.skip_full_tests == 'true'`.
- **Windows release smoke gate (`windows-release-smoke`)**: Runs on `windows-latest` after `build-windows`, and blocks `publish-github-release`. [`scripts/windows-release-smoke.ps1`](../../scripts/windows-release-smoke.ps1) exercises:
  1. **Conditional Phase 1 (N-1 → N upgrade & legacy installation-lock check)**: fails fast on missing `gh`/repo, auth/network errors, pagination errors, or repository-level 404, skipping only after paginated GitHub Releases enumeration (`releases?per_page=100&page=1..N`) exhausts all pages and confirms zero prior releases ship `Orbit-Windows-x64-setup.exe`. When a prior release is available, installs it, holds a legacy `%LOCALAPPDATA%\Orbit\orbit.exe` process lock, requires supervised `daemon up`, `/healthz` identity, live daemon verification using exact token-based CLI grammar matching (allowing legacy numeric `daemon.pid` in N-1 only), detached PTY terminal creation/interaction, and exact SHA-256 socket shim identification (`p_<16hex>.sock`), then upgrades silently to N and verifies version N-1 → N, zero write-lock failures, daemon and shim PID + UTC CreationEpoch + socket survival, and supervisor migration outside `%LOCALAPPDATA%\Orbit`.
  2. **Mandatory Phase 2 (N → N live daemon & detached shim survival)**: requires `orbit daemon up` supervisor installation and readiness to succeed with no detached fallback, mandates timestamped `pid:start_time` in `daemon.pid` verified to exact UTC epoch (≤ 1s) against `Win32_Process.CreationDate`, `orbit --json daemon status` / `/healthz` `host_id` identity, and registered `Orbit-Daemon-*` scheduled task XML matching current user SID, exact daemon role, canonical `$OrbitHome`, enabled/running state, and exact normalized executable equality with the live daemon outside `%LOCALAPPDATA%\Orbit`; creates a live detached PTY terminal, matches its exact `p_<sha256[0..8]>.sock` shim, runs silent NSIS reinstall over the live installation, and asserts exit code `0`, daemon and shim PID + UTC CreationEpoch + socket survival, and interactive terminal continuity.
  3. **Mandatory Phase 3 (NSIS clean uninstall)**: verifies silent NSIS uninstall removes binaries, shortcuts, and uninstall registry entries while preserving `%USERPROFILE%\.orbit`.
  4. **Mandatory Phase 4 (MSI N-1 → N upgrade or install/repair → clean uninstall lifecycle)**: exercises a real N-1 → N upgrade when a distinct prior `Orbit-Windows-x64.msi` exists (otherwise clean N MSI install + repair/reinstall), asserting `WindowsInstaller=1` registry provenance, binary layout, version, shortcut cleanup, and `%USERPROFILE%\.orbit` preservation.
- **Size-first release profile & automated cache hygiene**: Both root `Cargo.toml` and `apps/desktop/src-tauri/Cargo.toml` align `[profile.release]` on `opt-level = "s"`, `lto = "thin"`, `codegen-units = 16`, `strip = "symbols"`, `panic = "abort"` so shared workspace/Tauri dependency fingerprints reuse 100% of compiled crates across `CARGO_TARGET_DIR`. `Swatinem/rust-cache@v2` writes strictly on `refs/heads/main` (never `refs/tags/v*`). `nightly.yml` automatically refreshes all 7 main-branch Release Rust caches (Apple Native/Tauri/iOS + Windows x64/arm64 + Linux x64/arm64) via `workflow_call` (`release.yml` with `warm_caches_only: true`) and then executes [`scripts/prune-gh-caches.py`](../../scripts/prune-gh-caches.py) (`--budget-gib 9.0`) to remove tag-scoped caches, stale PR caches, duplicate `gradle-*`/`npm-*`/`v0-rust-*` entries on `main`, and evict lower-priority caches before release caches. Maintainers can also trigger warming on demand via `gh workflow run release.yml --ref main -f warm_caches_only=true`.
- **Pre-upload artifact smoke (`scripts/verify-release-artifacts.sh`)**: Verifies zero dynamic `NEEDED` libraries on Linux musl CLI + `--version`/`doctor` execution across OSes, PE machine architecture (`pe-arch` for `x64`/`arm64`) and NSIS/MSI headers (`windows-installer`), PowerShell AST + 5.1 syntax (`install-ps1`), 16 KB ELF page alignment on Android/HarmonyOS `.so` libraries, `.deb`/`.apk`/`.hap` payload integrity, and Mach-O verification before TestFlight upload.
- **Nightly (`nightly.yml`)**: Runs 4-process chaos stress tests (`e2e_stress_cross_env -- --ignored`), `windows-nightly-full` (full Windows workspace tests via `cargo-nextest`, `src-tauri` clippy/tests, and Windows frontend tests & guards), `cargo-deny` + `npm audit`, iOS `OrbitMobileChaosUITests` (`macos-latest` Xcode 26, overlapped Simulator boot, `TEST_RUNNER_ORBIT_STRICT_GATES=1`), automated release cache warming (`warm-release-caches`), and stale cache cleanup (`cache-hygiene`).

---

## 2. E2E Pitfall Regression Suite (`e2e_pitfall_regressions`)

[`crates/orbit-cli/tests/e2e_pitfall_regressions.rs`](../../crates/orbit-cli/tests/e2e_pitfall_regressions.rs) locks historical production failures behind automated E2E regressions (19 Unix-gated scenarios + 4 cross-platform scenarios running on Linux, macOS, and Windows):

| Test | Platform | Production Invariant Covered |
| --- | --- | --- |
| `pitfall_01_claude_no_off_by_one_on_multi_turn_interrupt_and_queue_flush` | Unix | Claude turn alignment across multi-turn interrupts and queue flush |
| `pitfall_02_codex_no_off_by_one_on_multi_turn_steer_and_interrupt` | Unix | Codex turn alignment across multi-turn steer and interrupts |
| `pitfall_02_codex_native_subagent_visible_during_and_after_parent_turn` | Unix | Codex native subagent visibility, child timeline recovery, and isolation of child failures from the parent turn |
| `pitfall_03_tail_first_pagination_fetch_before_and_lazy_tool_diff` | All | Tail-first timeline pagination (`SubscribeTimeline` / `FetchTimelineBefore`) and lazy large tool diffs |
| `pitfall_04_off_lan_relay_propagation_and_fleet_configure_host_relay` | All | Off-LAN fleet relay propagation via `ConfigureHostRelay` / `apply_relay_to_fleet` |
| `pitfall_05_mission_workspace_parallel_worktree_isolation_and_handle_alias` | Unix | Parallel worktree isolation and historical `@handle` alias resolution after renames |
| `pitfall_06_late_assistant_finalization_cross_turn_dedup_over_ws` | All | Cross-turn deduplication of late assistant finalizations over WebSocket |
| `pitfall_07_archive_agent_terminates_only_target_shim_pgid_without_signaling_siblings` | Unix | PGID termination safety (`-- -<pgid>` prevents `kill(-1)` signaling sibling processes) |
| `pitfall_08_multi_agent_non_interrupting_delivery_and_stall_recovery` | Unix | Non-interrupting FIFO inter-agent delivery, stall detection, and preserve-queue interrupt recovery |
| `pitfall_09_antigravity_interrupt_steer_bg_isolation_subagent_order_and_stderr` | Unix | Antigravity title sync, bg task isolation, steer rollback handoff, subagent ordering, and stderr surfacing |
| `pitfall_10_nonblocking_workspace_watcher_and_initializing_cancel` | Unix | Non-blocking pruned workspace watcher and clean cancel during `Initializing` |
| `pitfall_11_antigravity_open_rpc_background_wait_settles_and_wakes_without_stall` | Unix | Open-RPC background timer settle and wakeup continuity without foreground stall |
| `pitfall_12_antigravity_event_driven_wakeup_late_reply_and_acp_replay_dedup` | Unix | Event-driven `notify` wakeup late-reply recovery and idempotent ACP replay dedup |
| `pitfall_13_antigravity_watcher_no_deadlock_initializing_reattach_and_archive_ack` | Unix | `AgyBrainWatcher` lock-order deadlock prevention, initializing reattach, and confirmed workspace archive Ack |
| `pitfall_14_cross_provider_bg_wait_synthetic_plan_gate_and_permission_steer` | Unix | Cross-provider background waits, Codex synthetic plan gate draining, and Option A steer queueing |
| `pitfall_15_stale_cursor_subscribe_timeline_tail_jumps_and_pages_backward` | All | Stale-cursor tail jump on long timelines with seamless backward pagination |
| `pitfall_16_daemon_restart_clears_wedged_awaiting_permission_shim_and_preserves_siblings` | Unix | Hot-restart cleanup of wedged unrouted `AwaitingPermission` shims while preserving healthy sibling shims |
| `pitfall_17_shared_devbox_mesh_isolation_and_token_revocation` | Unix | Multi-user shared host mesh isolation and real-time Scoped Mesh Token revocation |
| `pitfall_18_antigravity_bg_still_running_notification_preserves_bg_wait` | Unix | Preserving background-wait state across `NotificationTimeoutSeconds` progress alerts |
| `pitfall_19_archive_while_spawning_no_ghost_subagent_and_no_close_echo` | Unix | Silent finish-subscription revocation on archive/kill (zero close echo) and ghost-subagent settlement |
| `pitfall_20_message_peer_no_orphan_sub_no_cycle_deadlock_and_no_false_working` | Unix | Atomic finish-subscription replacement, cycle deadlock immunity, and peer-wait non-false-working |
| `pitfall_21_session_state_ssot_no_phantom_resurrection_self_heal_and_silent_thinking` | Unix | Turn lifecycle SSOT across restarts, conditional phantom-running self-heal, and silent long-thinking protection |
| `pitfall_22_activity_state_machine_schedule_hijack_and_native_subagent_wait` | Unix | Orthogonal activity state machine, failed-timer non-hijack, and native subagent wait projection |

Additional domain E2E suites:
- **`e2e_orchestration.rs`**: Includes quantitative Barrier-First vs. async benchmarks (`scenario_14`), 16-subagent nested chaos stress (`scenario_15`), and concurrency/depth/remote-kill lifecycle gates (`scenario_16`).
- **`e2e_routing_and_failover.rs`**: Covers 10-role task routing, remote recommended routing pull (with HTTPS/SSRF enforcement), CLI harness inspection/updates & live model probing, up to 3 isolated account slots per provider, and in-place Tier-1 Codex account failover with prompt replay.
- **`e2e_voice.rs`**: Verifies voice config persistence, WAV transcription, client fallback, and authorization rejections using loopback servers.

> **Regression Rule**: Every production bug fix involving message ordering, cross-client state sync, relay routing, or multi-agent coordination must include a minimal regression test in the same PR.

---

## 3. Desktop Smoke, iOS Chaos UI & HarmonyOS Gates

### Desktop Headless Chrome CDP Smoke (`apps/desktop/scripts/smoke-render.mjs`)

Serves production static bundles over localhost and drives headless Chrome via CDP, asserting zero console/page errors across these scenarios:
1. `bare-browser-empty-host`
2. `mocked-tauri-active-session`
3. `mocked-tauri-paginated-large-session` (`total_turn_count: 120`, tail window `117..119`)
4. `mocked-tauri-history-scroll` (anchors across local pages and remote boundary merges, one request per top scroll, no overlapping rows after a height change)
5. `mocked-tauri-stage-find-cancellation` (an older page resolving after a query change preserves the current search target)
6. `mocked-tauri-local-settings` (floating modal, keyboard search/reset, drawer dismissal, focus restore)
7. `mocked-tauri-multi-host-settings` (host switching preserves section and MCP config stays host-scoped)
8. `mocked-tauri-windows-shell` (Windows desktop shell in an emulated browser environment)
9. `mocked-tauri-side-question-history` (restored tool steps show activity only while the answer is streaming)
10. `mocked-tauri-hermes-and-updates` (local and fleet update targets, Hermes CLI updates, sign-in and model selection in settings and a conversation)

### iOS Chaos Perf & Ghosting UI Suite (`OrbitMobileChaosUITests`)

[`apps/ios/UITests/OrbitMobileChaosUITests.swift`](../../apps/ios/UITests/OrbitMobileChaosUITests.swift) stress-tests long timelines, rapid thread switching, scroll anchor stability, 25 Hz streaming, and keyboard transitions. Under `TEST_RUNNER_ORBIT_STRICT_GATES=1`, `OrbitPerfProbe` enforces `main_thread_ffi == 0`, `steady_state_hangs (>= 250 ms) == 0`, `in_flight_stalls (>= 500 ms) == 0`, and `freezes (>= 1000 ms) == 0`.

### HarmonyOS PR Build & On-Device Hypium Suite

[`.github/workflows/harmony-ci.yml`](../../.github/workflows/harmony-ci.yml) validates HarmonyOS PRs with:
- N-API declaration sync (`bash scripts/check-ohos-dts-sync.sh --print-count`, **365** exports; regenerate with `--write`)
- Rust DTO fixtures (`export_dto_fixtures --check`) and ArkTS interface parity (`node scripts/check-harmony-dto-contract.mjs`, **29** fixtures / **28** interfaces)
- Trilingual resource & avatar checks (`node scripts/gen-harmony-strings.mjs --check`, `bash scripts/check-harmony-i18n.sh`, `node scripts/gen-harmony-avatars.mjs --check`)
- 500-frame host stage replay (`cargo test -p orbit-ffi-ohos --features perf-hooks --test stage_replay`)
- `x86_64` `.so` cross-compilation and unsigned debug HAP assembly (`entry@default`)

Before tagging releases with a connected HarmonyOS 7+ (API 26) device via `hdc`, build `entry@default` and `entry@ohosTest` debug HAPs with `--no-daemon --no-incremental`, run the Hypium test runner (`hdc shell aa test -b dev.orbit.harmony -m entry_test -s unittest OpenHarmonyTestRunner`), and verify `./apps/harmony/scripts/smoke.sh` and `./apps/harmony/scripts/perf/run-stream-replay.sh`.

---

## 4. Branch Protection Lockstep, PR Patrol & Docs Site

- **Required Check Lockstep**: Never rename or remove any of the 6 required CI status checks in `ci.yml` without updating repository branch protection rules in lockstep. `windows-rust-and-desktop-check` (`Windows Rust Check, Tests & Tauri Desktop Build`) uses step-level short-circuit skips so it always reports a green status on non-Windows PRs and is ready to be enforced as a required branch-protection check without blocking docs-only PRs.
- **Orbit Patrol Opt-In CI**: [`.github/workflows/orbit-pr-review.yml.example`](../../.github/workflows/orbit-pr-review.yml.example) runs read-only PR reviews built at the trusted base SHA, reading fork heads as Git objects and exporting JSON reports as workflow artifacts.
- **Documentation Site (`apps/docs`)**: Every PR touching `apps/docs/` validates both the interactive desktop demo (`apps/desktop/scripts/build-docs-demo.mjs`) and the Astro Starlight build inside `ci.yml`. [`.github/workflows/docs-pages.yml`](../../.github/workflows/docs-pages.yml) deploys manually via `workflow_dispatch` (re-enable `push: branches: [main]` once GitHub Pages Actions publishing is enabled in repository Settings).
