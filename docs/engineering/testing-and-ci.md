# Testing Strategy, E2E Regressions & CI/Release Pipelines

This document describes Orbit's local verification suite, end-to-end regression coverage, native macOS & mobile test gates, documentation showcase checks, and GitHub Actions CI/Release architecture.

---

## 1. CI & Release Parallel Pipeline Architecture

[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml), [`.github/workflows/release.yml`](../../.github/workflows/release.yml), [`.github/workflows/harmony-ci.yml`](../../.github/workflows/harmony-ci.yml), [`.github/workflows/testflight.yml`](../../.github/workflows/testflight.yml), and [`.github/workflows/nightly.yml`](../../.github/workflows/nightly.yml) combine change-scoped triggers, fast linking, parallel E2E sharding, and real artifact smoke verification:

### Pull Request & Push CI (`ci.yml`)

1. **`detect-changes` (`scripts/ci-detect-changes.py`) & Concurrency**:
   - Classifies changed paths into `docs_only`, `version_bump_only`, `release_bump_push`, `rust_core`, `desktop`, `docs_site`, `ios`, `ios_swift`, `macos_native`, `android`, `android_app`, `harmony_app`, and `bindings_sync` (running all full-matrix outputs on non-release `main` pushes while scoping PR builds to touched surfaces).
   - Concurrency cancels superseded runs only on `pull_request` events (`cancel-in-progress: ${{ github.event_name == 'pull_request' }}`). Pushes to `main` use per-SHA concurrency groups so an immediately following `chore(release):` bump never cancels an in-flight macOS or Android CI run from the preceding feature commit.
   - All 6 required checks always report green while short-circuiting redundant compilation on `docs_only` or pure 10-file `version_bump_only` PRs (allowing accompanying `CHANGELOG.md` release notes while verifying line-level diffs on sensitive manifest/source files to prevent smuggled edits). Heavy cross-platform jobs run only when their paths are touched.
2. **`rust-quality-and-unit` (`Rust Format, Clippy & Unit Tests`)**:
   - **Fast static & contract gates (< 15 s)**: installer/release shell syntax (`bash -n` / `sh -n`), docs index & link hygiene (`bash scripts/check-docs-index.sh`), CI helper script syntax & unit tests (`scripts/test-ci-scripts.py`), 10-file version sync (`node scripts/check-version-sync.mjs`), mobile platform guards (`node scripts/check-mobile-guards.mjs`), Thin-UI Rust-core convergence & cross-bridge parity guards (`node scripts/check-thin-ui-guards.mjs`), HarmonyOS N-API/DTO/i18n/avatar checks, Android Lucide icon/avatar checks, and Cloudflare Worker unit tests (`services/cloud-sync-worker`).
   - **Fast Rust toolchain**: Uses `debug = 0` on Dev/Test CI jobs, `clang` + `mold` on Linux, unified `--features orbit-ffi-uniffi/desktop-ffi` Cargo graph across `cargo clippy` and `cargo-nextest` (`--workspace --lib --bins --test pr6_real_daemon_paths --test-threads=8`), and runs `bash scripts/sync-bindings.sh --check` whenever FFI/core files change.
3. **`e2e-regression-matrix`** (4 parallel shards sharing `Swatinem/rust-cache@v2` + `mold`, `TMPDIR=/tmp ... -- --test-threads=4`, identical across `ci.yml` and `release.yml`):
   - `Pitfall Regressions`: `-p orbit-cli --test e2e_pitfall_regressions`
   - `Relay E2EE & Isolation`: `-p orbit-cli --test e2e_relay_and_pty --test e2e_multi_user_isolation --test e2e_browser_noise`
   - `Orchestration & Fleet Mesh`: `-p orbit-cli --test e2e_orchestration --test e2e_scoped_mesh --test e2e_voice --test e2e_routing_and_failover`
   - `Workspace Sync & Worktree`: `-p orbit-cli --test e2e_workspace_sync_and_worktree`
4. **Cross-Platform Build & Smoke Jobs** (each bounded by `timeout-minutes`):
   - `desktop-frontend-build` (`Desktop Frontend Typecheck & Build`): runs whenever `desktop == 'true'` or `docs_site == 'true'`, building the standalone interactive desktop showcase (`apps/docs/scripts/build-showcase-demo.mjs` → `dist/desktop-demo/index.html`) and the bilingual `apps/docs` Astro Starlight site (`npm ci --prefer-offline && npm run build`).
   - `apple-macos-ci` (`Apple macOS CI (Native)`) & `apple-ios-ci` (`Apple iOS CI (Simulator & Release Guard)`): **2 dedicated `macos-15` Apple jobs** (selecting preinstalled Xcode 26.3+ with macOS 26 / iOS 26 SDKs to avoid `macos-26` pool starvation; `apple-ios-ci` sequences after `apple-macos-ci` via `if: always()` so single-slot free macOS queues never expire `apple-ios-ci`'s 15-minute acquisition timer while `apple-macos-ci` runs, and starts immediately at `t = 0` when `apple-macos-ci` skips). `apple-macos-ci` runs `OrbitAppleKit` SwiftPM unit tests and macOS `OrbitCoreFFI.xcframework` (`--platform macos --profile ci-sim --skip-bindgen`) + `OrbitMacTests` (including the 1,000-turn Stage benchmark). `apple-ios-ci` compiles `OrbitCoreFFI.xcframework` (`--sim-only --profile ci-sim --skip-bindgen`) before Simulator cold boot, runs `OrbitMobileLogicTests` + 8-mode launch smoke, shuts down the Simulator, and verifies the Release arm64 Swift Mach-O weak-capture guard (`check-ios-release-binary.py` when `ios_swift == 'true'`).
   - `android-build-check` (Ubuntu): builds `arm64-v8a` JNI (`--arm64-only --profile ci-sim --skip-bindgen`) on PRs and dual-ABI release JNI on `main`, verifies 16 KB ELF page alignment (`verify-release-artifacts.sh elf-16k`), and runs `testDebugUnitTest`, `assembleDebug`, plus `lintDebug` when `android_app == 'true'`.

### Release, TestFlight & Nightly (`release.yml`, `testflight.yml`, `nightly.yml`)

- **Consolidated parallel release jobs & fail-closed main-CI gate**: `release.yml` runs `verify-release-gate` (`scripts/verify-release-gate.py`) first to verify static guards, `--tag` 10-file version sync, and whether the latest non-`chore(release):` ancestor commit on `main` already passed all 6 required checks in `ci.yml` (failing closed to full Rust unit/4-shard E2E/Docs showcase suites on any missing, skipped, red, or non-tag run):
  - **Apple (`build-apple-release`, 1 sequential `macos-latest` runner, `timeout-minutes: 75`)**: compiles `orbit-ffi-uniffi` (`--features orbit-ffi-uniffi/desktop-ffi`) + `orbit-cli` together in one shared Cargo graph, packages/signs `Orbit-macOS-AppleSilicon.dmg` (+ `Orbit-macOS-Native-AppleSilicon.dmg` compatibility alias) + `orbit-cli-macos-arm64`, builds `--device-only --skip-bindgen` `OrbitCoreFFI.xcframework`, packages `Orbit-iOS-sideload.ipa`, and optionally cloud-signs/uploads to TestFlight when Apple TestFlight secrets are configured.
  - **Linux (`build-linux`, 2 jobs)**: builds and verifies pure static `musl` CLIs (`orbit-cli-linux-x64`, `orbit-cli-linux-arm64`) with zero dynamic `NEEDED` libraries.
  - **Android (`build-android-apk`, 1 job)**: builds `arm64-v8a` JNI (verified for 16 KB ELF alignment) and packages/signs `Orbit-Android-*.apk`.
  - **HarmonyOS (`build-harmony`, 1 job)**: downloads the HarmonyOS SDK once, builds both `arm64-v8a` & `x86_64` `.so` libraries reusing `orbit-rust-ohos-ci`, and assembles/verifies `Orbit-HarmonyOS.hap`.
  - `publish-github-release` requires every build job to succeed, and allows skipped test jobs only when `verify-release-gate.outputs.skip_full_tests == 'true'`.
- **Size-first release profile & cache hygiene**: `[profile.release]` uses `opt-level = "s"`, `lto = "thin"`, `codegen-units = 16`, `strip = "symbols"`, `panic = "abort"`. `Swatinem/rust-cache@v2` writes strictly on `refs/heads/main` (never `refs/tags/v*`). `nightly.yml` executes [`scripts/prune-gh-caches.py`](../../scripts/prune-gh-caches.py) (`--budget-gib 8.5`) to remove tag-scoped caches, stale PR caches, and duplicate `gradle-*`/`npm-*`/`v0-rust-*` entries on `main`, evicting lower-priority caches before release caches. Maintainers can pre-warm the Apple release cache via `gh workflow run release.yml --ref main -f warm_caches_only=true`.
- **Pre-upload artifact smoke (`scripts/verify-release-artifacts.sh`)**: Verifies zero dynamic `NEEDED` libraries on Linux musl CLI (`cli-linux`) + `--version`/`--help`/`doctor` execution across Linux and macOS (`cli-native`), 16 KB ELF page alignment on Android/HarmonyOS `.so` libraries (`elf-16k`), `.apk`/`.hap` payload integrity, and Mach-O verification before TestFlight upload.
- **Nightly (`nightly.yml`)**: Runs 4-process chaos stress tests (`e2e_stress_cross_env -- --ignored`), `cargo-deny` + `apps/docs` `npm audit`, iOS `OrbitMobileChaosUITests` (`TEST_RUNNER_ORBIT_STRICT_GATES=1`), and stale cache cleanup.

---

## 2. E2E Pitfall Regression Suite (`e2e_pitfall_regressions`)

[`crates/orbit-cli/tests/e2e_pitfall_regressions.rs`](../../crates/orbit-cli/tests/e2e_pitfall_regressions.rs) locks historical production failures behind automated E2E regressions across Linux and macOS:

| Test | Platform | Production Invariant Covered |
| --- | --- | --- |
| `pitfall_01_claude_no_off_by_one_on_multi_turn_interrupt_and_queue_flush` | Unix | Claude turn alignment across multi-turn interrupts and queue flush |
| `pitfall_02_codex_no_off_by_one_on_multi_turn_steer_and_interrupt` | Unix | Codex turn alignment across multi-turn steer and interrupts |
| `pitfall_02_codex_native_subagent_visible_during_and_after_parent_turn` | Unix | Codex native subagent visibility, child timeline recovery, and isolation of child failures from the parent turn |
| `pitfall_03_tail_first_pagination_fetch_before_and_lazy_tool_diff` | Unix | Tail-first timeline pagination (`SubscribeTimeline` / `FetchTimelineBefore`) and lazy large tool diffs |
| `pitfall_04_off_lan_relay_propagation_and_fleet_configure_host_relay` | Unix | Off-LAN fleet relay propagation via `ConfigureHostRelay` / `apply_relay_to_fleet` |
| `pitfall_05_mission_workspace_parallel_worktree_isolation_and_handle_alias` | Unix | Parallel worktree isolation and historical `@handle` alias resolution after renames |
| `pitfall_06_late_assistant_finalization_cross_turn_dedup_over_ws` | Unix | Cross-turn deduplication of late assistant finalizations over WebSocket |
| `pitfall_07_archive_agent_terminates_only_target_shim_pgid_without_signaling_siblings` | Unix | PGID termination safety (`-- -<pgid>` prevents `kill(-1)` signaling sibling processes) |
| `pitfall_08_multi_agent_non_interrupting_delivery_and_stall_recovery` | Unix | Non-interrupting FIFO inter-agent delivery, stall detection, and preserve-queue interrupt recovery |
| `pitfall_09_antigravity_interrupt_steer_bg_isolation_subagent_order_and_stderr` | Unix | Antigravity title sync, bg task isolation, steer rollback handoff, subagent ordering, and stderr surfacing |
| `pitfall_10_nonblocking_workspace_watcher_and_initializing_cancel` | Unix | Non-blocking pruned workspace watcher and clean cancel during `Initializing` |
| `pitfall_11_antigravity_open_rpc_background_wait_settles_and_wakes_without_stall` | Unix | Open-RPC background timer settle and wakeup continuity without foreground stall |
| `pitfall_12_antigravity_event_driven_wakeup_late_reply_and_acp_replay_dedup` | Unix | Event-driven `notify` wakeup late-reply recovery and idempotent ACP replay dedup |
| `pitfall_13_antigravity_watcher_no_deadlock_initializing_reattach_and_archive_ack` | Unix | `AgyBrainWatcher` lock-order deadlock prevention, initializing reattach, and confirmed workspace archive Ack |
| `pitfall_14_cross_provider_bg_wait_synthetic_plan_gate_and_permission_steer` | Unix | Cross-provider background waits, Codex synthetic plan gate draining, and Option A steer queueing |
| `pitfall_15_stale_cursor_subscribe_timeline_tail_jumps_and_pages_backward` | Unix | Stale-cursor tail jump on long timelines with seamless backward pagination |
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

## 3. Native macOS, iOS Chaos UI & HarmonyOS Gates

### Native macOS & `OrbitAppleKit` Suite (`OrbitMacTests`)

- `swift test --package-path apps/apple/Packages/OrbitAppleKit` validates shared Apple logic, design tokens, and avatar/markdown helpers with zero Rust build prerequisites (fresh-clone safe).
- `OrbitMacTests` (run in `apple-macos-ci` after `scripts/build-apple-xcframework.sh --platform macos --profile ci-sim --skip-bindgen`) verifies AppKit/SwiftUI bindings, sidecar isolation, and the 1,000-turn Stage scroll benchmark.

### iOS Chaos Perf & Ghosting UI Suite (`OrbitMobileChaosUITests`)

[`apps/ios/UITests/OrbitMobileChaosUITests.swift`](../../apps/ios/UITests/OrbitMobileChaosUITests.swift) stress-tests long timelines, rapid thread switching, scroll anchor stability, 25 Hz streaming, and keyboard transitions. Under `TEST_RUNNER_ORBIT_STRICT_GATES=1`, `OrbitPerfProbe` enforces `main_thread_ffi == 0`, `steady_state_hangs (>= 250 ms) == 0`, `in_flight_stalls (>= 500 ms) == 0`, and `freezes (>= 1000 ms) == 0`.

### HarmonyOS PR Build & On-Device Hypium Suite

[`.github/workflows/harmony-ci.yml`](../../.github/workflows/harmony-ci.yml) validates HarmonyOS PRs with:
- N-API declaration sync (`bash scripts/check-ohos-dts-sync.sh --print-count`, **364** exports; regenerate with `--write`)
- Rust DTO fixtures (`export_dto_fixtures --check`) and ArkTS interface parity (`node scripts/check-harmony-dto-contract.mjs`, **29** fixtures / **28** interfaces)
- Trilingual resource & avatar checks (`node scripts/gen-harmony-strings.mjs --check`, `bash scripts/check-harmony-i18n.sh`, `node scripts/gen-harmony-avatars.mjs --check`)
- 500-frame host stage replay (`cargo test -p orbit-ffi-ohos --features perf-hooks --test stage_replay`)
- `x86_64` `.so` cross-compilation and unsigned debug HAP assembly (`entry@default`)

Before tagging releases with a connected HarmonyOS NEXT 7+ (API 26) device via `hdc`, build `entry@default` and `entry@ohosTest` debug HAPs with `--no-daemon --no-incremental`, run the Hypium test runner (`hdc shell aa test -b dev.orbit.harmony -m entry_test -s unittest OpenHarmonyTestRunner`), and verify `./apps/harmony/scripts/smoke.sh` and `./apps/harmony/scripts/perf/run-stream-replay.sh`.

---

## 4. Branch Protection Lockstep, PR Patrol & Docs Site

- **Required Check Lockstep**: Never rename or remove any of the 6 required CI status checks in `ci.yml` (`Rust Format, Clippy & Unit Tests`, 4 `E2E (...)` shards, and `Desktop Frontend Typecheck & Build`) without updating repository branch protection rules in lockstep.
- **Orbit Patrol Opt-In CI**: [`.github/workflows/orbit-pr-review.yml.example`](../../.github/workflows/orbit-pr-review.yml.example) runs read-only PR reviews built at the trusted base SHA, reading fork heads as Git objects and exporting JSON reports as workflow artifacts.
- **Documentation Site (`apps/docs`)**: Every PR touching `apps/docs/`, `assets/`, or shared client crates validates both the standalone interactive desktop demo (`apps/docs/scripts/build-showcase-demo.mjs`) and the Astro Starlight build inside `ci.yml` (`desktop-frontend-build`). [`.github/workflows/docs-pages.yml`](../../.github/workflows/docs-pages.yml) deploys manually via `workflow_dispatch` (re-enable `push: branches: [main]` once GitHub Pages Actions publishing is enabled in repository Settings).
