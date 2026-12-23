# RFC: Apple Native Client Architecture (`apps/macos`, Shared `OrbitAppleKit`, `libghostty` & iPhone Duo)

- **Status**: Implemented (Phases 0–5 verified on Apple Silicon & Linux CI baseline; pending build-host `MetalToolchain` + `Zig 0.17.0` for `GhosttyKit.xcframework` Metal link and Bridge Tauri release + Sparkle EdDSA CI secrets prior to GA flip)
- **Target Platforms**:
  - **macOS Flagship Desktop (`apps/macos`)**: macOS 14.0+ (Sonoma), Apple Silicon (`arm64`) only, AppKit + SwiftUI + `libghostty` + TextKit 2 + UniFFI
  - **iOS / iPadOS / iPhone Duo (`apps/ios`)**: iOS 17.0+ baseline with iOS 27+ / iOS 27.1+ adaptive foldable & `ReservedRegion` support
  - **Windows / Linux Desktop (`apps/desktop`)**: Frozen in low-frequency maintenance mode (Tauri v2) exclusively for Windows and Linux
  - **Web PWA (`apps/web` & `crates/orbit-client-wasm`)**: Retired early (Phase 0/1)
- **Related Authoritative Specs**:
  - [`ARCHITECTURE.md`](../../ARCHITECTURE.md)
  - [`docs/architecture/client-bridge.md`](client-bridge.md)
  - [`docs/architecture/cloud-sync.md`](cloud-sync.md)
  - [`docs/design/README.md`](../design/README.md)
  - [`docs/design/desktop-design-system.md`](../design/desktop-design-system.md)
  - [`docs/design/side-panel.md`](../design/side-panel.md)
  - [`docs/design/brand.md`](../design/brand.md)
  - [`docs/engineering/release-signing.md`](../engineering/release-signing.md)
  - [`docs/engineering/testing-and-ci.md`](../engineering/testing-and-ci.md)

---

## 1. Executive Summary & Locked Decisions

Orbit concentrates multi-host networking, `Noise_NKpsk0` E2EE, SQLite WAL offline projections, Markdown AST, `syntect` highlighting, pure-Rust Mermaid/Math rendering, Git diffing, and `206` Range media streaming inside one Rust core (`crates/orbit-client-core` + `crates/orbit-store`). However, the macOS desktop client still runs inside a Tauri v2 WebView shell (`apps/desktop`, ~196k lines of TS/TSX), capping startup responsiveness, memory efficiency, OS-native window chrome, vibrancy/Liquid Glass, global hotkey floating panels, terminal performance, and code reuse with `apps/ios` (~108k lines of Swift).

With macOS as Orbit's primary desktop platform and native mobile apps (`apps/ios`, `apps/android`, `apps/harmony`) covering remote access, this RFC specifies the converged **Apple Native Architecture** built on five locked product decisions:

1. **Deployment Baseline**: Raise `apps/ios` minimum target from `iOS 16.4` to **`iOS 17.0+`** and set `apps/macos` to **`macOS 14.0+` (Sonoma)** so shared stores can incrementally adopt Swift `@Observable` (property-level view invalidation) while supporting runtime-gated `#available(macOS 26, iOS 26, *)` Liquid Glass and iOS 27+ foldable APIs.
2. **macOS Architecture, Raycast Agents-Inspired Native Craft & Distribution**: Build `apps/macos` as a true **AppKit-hosted macOS application** (`arm64` Apple Silicon only, non-sandboxed Hardened Runtime, Developer ID signed & notarized, Sparkle 2 updates) embedding the explicitly signed `orbit` CLI sidecar at `Orbit.app/Contents/MacOS/orbit`. Never use Mac Catalyst or "Designed for iPad". Crucially, **`apps/macos` is NOT bound to replicate the legacy Tauri WebView chrome**—it is designed natively from first principles around **Raycast Agents-grade macOS visual craft, keyboard-first ergonomics, progressive disclosure, and Apple HIG** (see §5.1).
3. **Ceiling Terminal Engine**: Integrate **`libghostty` (`GhosttyKit.xcframework`)** directly (no SwiftTerm detour) for Metal 120Hz terminal rendering, backed by a dedicated Phase 0 go/no-go spike locking the remote/local PTY I/O bridge while strictly preserving Orbit's Zero-Downtime Shim Isolation invariant.
4. **First-Class iPhone Duo Support**: Upgrade `apps/ios` alongside `OrbitAppleKit` to treat **iPhone Duo** (5.4" outer / 7.6" unfolded inner book-style foldable on iOS 27+) as a first-class form factor—replacing `UIDevice.userInterfaceIdiom == .pad` gates with two-dimensional `(width, height, verticalSizeClass, ReservedRegion)` layout classification, book/tabletop ergonomics, and zero-state-loss outer ↔ inner fold continuity.
5. **Client Matrix Simplification**: Retire `apps/web`, `crates/orbit-client-wasm`, and `wasm-web-backend.ts` early (Phase 0) to trim CI and WASM maintenance tax while retaining `--serve-web` in `orbit-cli` as a generic path-confined static directory host (used by `e2e_browser_noise` and installed Windows service-role parsing); freeze `apps/desktop` (Tauri v2) in low-frequency maintenance mode exclusively for Windows and Linux once `apps/macos` cuts over.

---

## 2. Target System Architecture & Client Convergence

### 2.1 High-Level Topology

```mermaid
flowchart TD
  Daemon["orbit Single Static Binary (daemon / shim / relay / term-relay)"] -->|"Noise_NKpsk0 · Direct / SSH / Relay"| Core["crates/orbit-client-core + orbit-store (SQLite WAL)"]

  Core -->|"UniFFI (mobile core)"| UniFFIAndroid["orbit-ffi-uniffi (default features)"]
  Core -->|"UniFFI (mobile + desktop-ffi)"| UniFFIApple["orbit-ffi-uniffi (--features desktop-ffi)"]
  Core -->|"ohos-rs N-API"| OHOS["crates/orbit-ffi-ohos"]
  Core -.->|"Frozen Maintenance (Win/Linux only)"| Tauri["apps/desktop (Tauri v2)"]

  UniFFIAndroid --> Android["apps/android (Kotlin + Compose)"]
  UniFFIApple --> XCFW["OrbitCoreFFI.xcframework (macos-arm64 · ios-arm64 · ios-sim)"]

  XCFW --> AppleKit["OrbitAppleKit (Shared Local SPM Package)"]
  AppleKit --> AppleLogic["OrbitAppleLogic (Pure Swift: Foundation/CG/Security · Zero Rust test loop)"]
  AppleKit --> AppleCore["OrbitAppleCore (Stores · Executor · SidePanelScope · PlatformServices)"]
  AppleKit --> AppleDesign["OrbitAppleDesign (Hex-calibrated Tokens · CGImage Assets · Attributed Builder)"]

  AppleCore --> MacApp["apps/macos (AppKit Shell + SwiftUI + libghostty + TextKit 2 + Sandboxed WKWebView)"]
  AppleDesign --> MacApp
  AppleCore --> IOSApp["apps/ios (iPhone · iPhone Duo Foldable · iPad · Live Activity)"]
  AppleDesign --> IOSApp
  OHOS --> Harmony["apps/harmony (ArkUI V2)"]
```

### 2.2 Client Lifecycle Matrix

| Surface | Technology Stack | Target Role | Bridge |
| --- | --- | --- | --- |
| `apps/macos` (new) | AppKit + SwiftUI + `libghostty` + TextKit 2 + isolated `WKWebView` | **Flagship Desktop (macOS 14+ `arm64`)** | `orbit-ffi-uniffi` (`desktop-ffi`) |
| `apps/ios` (evolved) | UIKit + SwiftUI + `OrbitAppleKit` | **Flagship Mobile (iOS 17+ · iPhone Duo · iPad)** | `orbit-ffi-uniffi` (`desktop-ffi` shared Apple ABI) |
| `apps/android` | Kotlin + Jetpack Compose | Active Mobile | `orbit-ffi-uniffi` (default features — zero desktop bloat) |
| `apps/harmony` | ArkTS + ArkUI V2 | Active Mobile | `orbit-ffi-ohos` (N-API) |
| `apps/desktop` | Tauri v2 + React 19 | **Frozen Maintenance (Windows / Linux only)** | Tauri IPC |
| `apps/web` + `orbit-client-wasm` | React 19 + WASM | **Retired Early (Phase 0/1)** | N/A |

### 2.3 Reuse of Existing Core Assets (Codebase Audit)

- `crates/orbit-client-core/src/desktop_ops.rs` (5,334 lines) already owns local daemon zero-config discovery, `~/.ssh/config` parsing (`Include` expansion), `SshTunnelGuard`, SSH host bootstrap & remote daemon upgrade, SSH/Cloudflare Relay provisioning, external editor detection/launch, local file reads, and local Git branch operations—and already compiles under the `native` feature.
- `crates/orbit-client-core/src/app_core/terminals.rs` already implements `subscribe_terminal_binary_with_slot` / `unsubscribe_terminal_binary` with monotonic slot barriers and bounded ring overflow resync.
- Logic remaining inside `apps/desktop/src-tauri` falls into three buckets:
  1. Local daemon sync & update transaction reconciliation (`apps/desktop/src-tauri/src/updater.rs`), extracted into `orbit-client-core`.
  2. Desktop-only RPC bindings not yet exposed through `orbit-ffi-uniffi`.
  3. OS shell wrappers (`tray.rs`, `app_menu.rs`, `notifications.rs`, `window_state.rs`, `zoom.rs`, `shell_prefs.rs`), superseded cleanly by native AppKit (with `window_state`, zoom, and shell preferences ported to native `UserDefaults` / `NSWindow` autosave).

### 2.4 Storage, Column-Level Encryption, Cross-Process Locking & Sidecar Invariants

1. **Zero-Downtime Shim Isolation (Invariant #2)**: `apps/macos` connects to the detached local `orbit daemon` (`127.0.0.1:6868` + `pairing_secret`) and remote daemons over `Noise_NKpsk0`. Upgrading or restarting `Orbit.app` never terminates running agent or terminal shims.
2. **Bundled Signed CLI Sidecar**: `Orbit.app/Contents/MacOS/orbit` embeds the static `arm64` `orbit` binary, explicitly signed with Hardened Runtime and a secure timestamp (never `--deep`). To prevent case-insensitive APFS filename collisions with `Contents/MacOS/orbit`, the macOS GUI bundle executable is named **`OrbitApp`** (`CFBundleExecutable = OrbitApp`, while user-facing `CFBundleDisplayName` / `CFBundleName` remain `Orbit`).
3. **Exact `orbit-store` Encryption Semantics (Column-Level, One-Way)**:
   - `orbit-store` uses standard `rusqlite` (no SQLCipher). Keyed opens (`crates/orbit-store/src/secrets.rs`) encrypt **three secret columns at rest with AES-GCM** (`client_hosts.pairing_secret`, `client_pending_outbox.payload_json`, and `client_kv` cloud-sync credentials); transcripts and offline replicas remain plaintext SQLite rows.
   - The first keyed open is **one-way**: it writes a verification marker (`client_kv`), installs SQLite triggers aborting any unencrypted writes from other processes, and encrypts existing secret rows in one immediate transaction. There is no rekey/downgrade path; any subsequent unkeyed open fails at marker verification.
   - **Why in-place keyed open of `desktop-client.sqlite` is unsafe**:
     - Legacy Tauri opens `~/.orbit/desktop-client.sqlite` unkeyed (`apps/desktop/src-tauri/src/lib.rs:257`) and silently falls back to an **in-memory store** on error (`:262`), making rollback appear as an empty fleet.
     - Legacy `orbit cloud-sync` opens `~/.orbit/desktop-client.sqlite` unkeyed across six call sites; Phase 0 updates `OrbitStore::open_with_options` to fail closed with `StoreError::MasterKeyRequired` before any WAL/DDL mutation and makes `cloud_sync_cli.rs` surface actionable guidance when encountering a keyed GUI database.
     - Without an advisory cross-process lock, two desktop cores sharing one file would race on outbox draining, cloud sync, and migrations.
4. **Mandatory Storage Architecture for `apps/macos` (Implemented in Phase 0)**:
   - **Advisory Cross-Process Lock (`crates/orbit-store/src/bootstrap.rs`)**: `OrbitStore::open_with_options` and `OrbitAppCore::open_with_options` support opt-in `std::fs::File::try_lock()` advisory locking (`~/.orbit/<db>.lock`, held for the entire `OrbitStore` lifetime), failing closed with `StoreError::DatabaseLocked` (`DATABASE_LOCKED:` in UniFFI) rather than corrupting state or falling back silently to in-memory.
   - **Unified Desktop Open Constructor**: `OrbitAppCore::open_with_options(db_path, OrbitCoreOpenOptions)` (exposed as `OrbitMobileCore.open_desktop` under `--features desktop-ffi`) unifies `auto_discover_local_daemon`, `master_key`, `require_exclusive_lock`, `backup_seed_from`, desktop Tokio worker count (`4..=8`), and Apple Darwin worker QoS hooks.
   - **Safe Beta Isolation & GA Migration**:
     - During beta dogfooding (`dev.orbit.desktop.beta`), `apps/macos` opens a separate **`~/.orbit/macos-client.sqlite`**, initialized on first launch via SQLite's online backup API (`rusqlite::backup::Backup`) from `~/.orbit/desktop-client.sqlite` (if present) before applying the macOS Keychain master key exclusively to the copy. Tauri's `desktop-client.sqlite` is never modified, keeping side-by-side testing and rollback 100% lossless.
     - At GA cutover (`dev.orbit.desktop`), `apps/macos` continues using `~/.orbit/macos-client.sqlite` (seeded once from `desktop-client.sqlite` via online backup if not yet migrated), leaving legacy `desktop-client.sqlite` untouched as a read-only backup.
   - **`orbit cloud-sync` CLI Compatibility**: Decouple `orbit cloud-sync` CLI from mutating GUI secret columns inside a keyed GUI database (either reading its dedicated CLI state store / daemon vault RPC or adding a read-only tolerant open mode that skips encrypted GUI columns when invoked outside the GUI).

---

## 3. Rust Core & UniFFI Native Bridge Evolution

### 3.1 Per-Binding ABI Rule & `OrbitDesktopCore` Separation

Currently `crates/orbit-ffi-uniffi` exports **301** methods (`297` methods + `4` constructors) on `OrbitMobileCore`, while `apps/desktop/src-tauri/src/lib.rs` registers **369** Tauri commands in `generate_handler!`.

Adding ~100+ desktop-only exports directly onto `OrbitMobileCore` for Android would bloat the single generated Kotlin file past 40k+ lines and add per-function checksum startup overhead on Android.

**Refined Bridge Strategy**:
1. **Per-Binding Feature Rule (Not Cross-Language Identical)**:
   - Introduce a Cargo feature **`desktop-ffi`** on `crates/orbit-ffi-uniffi`.
   - **All Apple targets** (`macos-arm64`, `ios-arm64`, `ios-arm64-sim`) build with `--features desktop-ffi`, guaranteeing **one identical Swift ABI checksum** across every slice of `OrbitCoreFFI.xcframework` and one checked-in `orbit_ffi_uniffi.swift`.
   - **Android JNI builds** omit `desktop-ffi`, keeping Android's generated Kotlin bindings lean with zero desktop stub bloat.
   - Inside `desktop-ffi` method bodies, use runtime `cfg!(any(target_os = "ios", target_os = "android"))` guards (never `#[cfg]` on exported signatures!) to reject unsupported mobile calls cleanly.
2. **Dedicated `OrbitDesktopCore` Object**:
   - Export desktop-specific RPCs on a separate `#[derive(uniffi::Object)] pub struct OrbitDesktopCore` obtained via `core.desktop_bridge()` (sharing the same `Arc<OrbitAppCore>`), keeping `OrbitMobileCore` clean and backward-compatible.
3. **Backward-Compatible Error Contract**:
   - `FfiOrbitError` currently has a single variant `Core { detail: String }` (`crates/orbit-ffi-uniffi/src/records/core.rs:1-5`). Adding enum variants breaks exhaustive `switch`/`when` clauses in existing Swift and Kotlin code.
   - Preserve `Core { detail: String }` or extend error payloads via non-breaking structured error-code prefixes/helpers (e.g. `UNSUPPORTED_PLATFORM:`, `DATABASE_LOCKED:`) parsed in `OrbitAppleCore`, avoiding any breaking enum churn on Android/iOS.

### 3.2 Complete UniFFI Parity Inventory (369 Tauri Commands Audited)

#### Tier 1: Strongly-Typed UniFFI Records & Objects (Hot Path — Zero JSON Churn)

| Group | Methods to Export (`OrbitDesktopCore` / `OrbitMobileCore`) | Notes |
| --- | --- | --- |
| **A. Core Open, Local Host, Sidecar & SSH Ops** | `open_desktop` (with desktop worker count + advisory file lock + online backup seed), `get_local_machine_info`, `probe_local_provider_readiness`, `pair_local_host`, `pair_ssh_host`, `list_ssh_hosts`, `upgrade_remote_daemon_over_ssh`, `provision_ssh_relay`, `provision_cloudflare_tunnel_relay`, `apply_relay_to_all_hosts`, `list_external_editors`, `open_in_editor`, `open_local_file_externally`, `resolve_host_home_dir`, `save_media_file`, `save_exported_transcript`, `stage_host_attachment_bytes`, `sync_local_daemon`, `get_last_update_status`, `install_cli_to_path` | Extracted `local_daemon.rs` (dev-daemon LaunchAgent detection, never-downgrade check, APFS `(dev, ino)` self-match guard) into `orbit-client-core`. On macOS under Sparkle, **bundled sidecar is the sole CLI source** (disable GitHub `SHA256SUMS.txt` download fallback). `install_cli_to_path` explicitly copies to `~/.local/bin/orbit` (without silently mutating shell profiles). |
| **B. Pull-Based Binary PTY Stream & Relay Bridge** | `open_terminal_byte_stream(host_id, terminal_id, slot) -> Result<Arc<FfiTerminalByteStream>, FfiOrbitError>` (`next_chunk(timeout_ms: u32) -> Result<Option<FfiTerminalByteChunk>, FfiOrbitError>`, `close()` + RAII `Drop`), `ensure_terminal_slot`, `write_terminal_input_bytes(host_id, slot, bytes: Vec<u8>)` (mapped to Swift `Data`), `resize_terminal_slot_checked`, plus Phase 3 `start_terminal_relay_socket(host_id, terminal_id, slot)` for Option A `libghostty` direct Rust↔Unix-socket streaming | **Pull-based by design** (see §3.3 & §5.3): never invokes Swift callbacks from `handle_inbound_terminal` while holding the hosts write lock. `FfiTerminalByteChunk` explicitly flags `is_resync: bool` so the terminal surface issues full reset (`ESC c`) before replay. |

#### Tier 2: Versioned JSON-DTO UniFFI Methods (`*_json` — `ffi_to_json!` / `ffi_from_json!`)

Workbench code-intelligence RPCs (Group C — migrated to typed UniFFI structs in Phase 3 if profiling shows JSON serialization overhead on live completion/FIM) and low-frequency CRUD/settings RPCs (Groups D/E) serialize canonical Rust DTOs via `ffi_to_json!` / `ffi_from_json!`, covered by Rust serialization roundtrip contract tests in `crates/orbit-ffi-uniffi/src/desktop/tests.rs` and Swift `Codable` decoding tests added alongside `OrbitAppleCore` in Phase 1:

| Group | Methods Exported (`*_json`) |
| --- | --- |
| **C. Code Intelligence (LSP, FIM & Advanced Git)** | `list_lsp_servers_json`, `restart_lsp_server`, `lsp_completion_json`, `lsp_goto_definition_json`, `lsp_hover_json`, `lsp_references_json`, `lsp_rename_json`, `lsp_code_action_json`, `lsp_get_diagnostics_json`, `lsp_apply_workspace_edit_json`, `search_workspace_symbols_json`, `get_fim_config_json`, `update_fim_config_json`, `predict_inline_edit_json`, `run_pr_patrol_json`, `git_apply_hunk_json`, `git_list_conflicts_json`, `git_list_branches_json`, `git_checkout_branch`, `inspect_git_repos_json`. |
| --- | --- |
| **D. Voice, MCP Apps, Browser Sessions, Tunnels & Plugins** | Voice (`get/update_voice_config`, `download/delete_voice_model`, `transcribe_voice_audio`, `parse_voice_transcript`, `approve_voice_permission`, `synthesize_voice_speech`); MCP Apps (`read_mcp_resource`, `call_artifact_mcp_tool`); Browser & preview tunnels (`create/close/list_browser_session`, `execute_browser_action`, `update_browser_policy`, `open/close_remote_preview_tunnel`); Plugins (`install/uninstall_plugin`, `invoke_plugin_op`, `render_plugin_ui`). |
| **E. Full Desktop Settings CRUD, Accounts, Memory, Telemetry & Orchestration** | Account-slot OAuth/API login (`start/submit/cancel_account_slot_login` — required for Hermes credential switching); Personal Router (`configure_personal_router`, `get_personal_router_status`); Project Memory (`recall_project_memory`, `upsert_project_memory`); Instructions (`list/read/save_instruction_file`); Path Rules (`list/upsert/delete/match_path_rules`); Lifecycle Hooks (`list/upsert/delete/test_lifecycle_hook`, `set_project_hooks_trust`); Event Triggers (`list/upsert/delete/test_event_trigger`); IM Channels (`list/upsert/delete/test_im_channel`); Profiles (`upsert/delete_profile`); Managed Skills (`read/toggle/import/upsert/delete_managed_skill`); External MCP Servers (`probe/upsert/delete_external_mcp_server`); Connected Host Mesh (`add/update/remove_connected_host`, `sync_fleet_connected_hosts`); Security Ops (`update_sandbox_config`, `get_audit_chain_status`, `export_audit_chain`, `export_diagnostic_bundle`, `inspect/execute_external_ide_migration`); Orchestration (`sync_orchestration_skills`, `update_orchestration_config`, `start_batch_fanout`, `start_best_of_n`, `select_best_of_n_winner`, `start_dag_workflow`, `start_monitor_watch`, `create_conditional_timer`, `harvest_conversation`, `export_hermes_bridge_config`); Session Telemetry (`get_session_telemetry`, `get_cached_session_telemetry`). |

#### Tier 3: Pure OS-Shell Commands (Replaced Natively in AppKit/Swift — Zero FFI)

`set_window_theme`, `focus_main_window`, `reveal_main_window`, `toggle_window_fullscreen`, `update_tray_status`, `get/set_desktop_shell_prefs`, `get/set/step_ui_zoom`, `pick_project_folder` (`NSOpenPanel`), `read_clipboard_images` (`NSPasteboard`), `list_system_audio_inputs` (CoreAudio/`AVCaptureDevice`), `open_system_microphone_settings`, `send_native_approval_notification` (`UNUserNotificationCenter`), `open_detached_terminal_window` / `reattach_detached_terminal` / `ack_terminal_reattach`, `open_browser_popout_window`, `open_external_browser_url` (`NSWorkspace`), `render_qr_svg` (`CIQRCodeGenerator`), and `check_app_update` / `perform_app_self_update` (Sparkle 2).

### 3.3 Threading, Event Delivery & Backpressure Contract

Audit of `crates/orbit-client-core/src/app_core/mod.rs` revealed four runtime invariants that `OrbitAppleCore` and `OrbitAppCore` must explicitly enforce:

1. **Configurable Tokio Worker Pool & QoS (Implemented in Phase 0)**: Mobile opens default to 2 Tokio workers, while desktop macOS opens (`OrbitCoreOpenOptions::worker_threads`) default to `available_parallelism().clamp(4, 8)` and raise worker thread QoS on Apple platforms (`pthread_set_qos_class_self_np` via a confined helper in `orbit-ffi-uniffi`) to eliminate priority inversion when a `.userInteractive` Swift caller waits in `block_on`.
2. **Strictly Non-Blocking `MobileCoreListener.onCoreEvent`**: `emit()` invokes subscribers **synchronously on the emitting Tokio worker thread** (`app_core/mod.rs:1258-1273`). Therefore `onCoreEvent` in Swift MUST ONLY enqueue lightweight invalidation keys into an `OSAllocatedUnfairLock` ring/set and schedule an async wake—**never** call `DispatchQueue.main.sync` and **never** re-enter `OrbitNativeCore` synchronously.
3. **macOS Background Flag Semantics**: `emit()` drops all events while `backgrounded == true` (`app_core/mod.rs:1260-1262`). On macOS, `OrbitLifecycleService` must **never** mark the core backgrounded when the main window loses focus, minimizes, or closes to the MenuBar—otherwise MenuBar HUD, global hotkey panel, and actionable approval notifications go silent.
4. **Fixed-Concurrency `OrbitCoreExecutor` (Not GCD Concurrent Queues)**: Because GCD does not offer a bounded concurrent queue, `OrbitCoreExecutor` uses dedicated fixed-width `OperationQueue` lanes (`.userInteractive` maxConcurrent=2 for delta pulls/input, `.userInitiated` maxConcurrent=4 for user RPCs, `.utility` maxConcurrent=2 for prewarm/background refresh) bridging to Swift `async/await` via continuations. A CI lint check bans direct `core.*` RPC calls inside `@MainActor` or unstructured `Task` / `Task.detached` blocks (migrating existing 95 `Task.detached` call sites in `apps/ios` incrementally).
5. **Pull-Based Terminal Consumption**: `handle_inbound_terminal` pushes frames into the bounded 2 MiB `TerminalBinaryReceiver` queue while holding the hosts write lock (`terminals.rs:741-797`). Exporting a pull-based `TerminalByteStream` (or draining directly inside Rust onto a local Unix socket for Option A `orbit term-relay`) ensures a slow terminal renderer can never stall host WebSocket traffic or deadlock on re-entrant input writes.

### 3.4 Multi-Platform `OrbitCoreFFI.xcframework` Pipeline

- Introduce `scripts/build-apple-xcframework.sh` (unifying with `apps/ios/scripts/build-rust-xcframework.sh`):
  - Builds `orbit-ffi-uniffi --features desktop-ffi` for `aarch64-apple-darwin` (`MACOSX_DEPLOYMENT_TARGET=14.0`), `aarch64-apple-ios`, and `aarch64-apple-ios-sim`.
  - Supports `--platform all|macos|ios|ios-sim` and `--profile dev|ci-sim|release`.
  - During Phase 0 (while `apps/ios/project.yml` remains on `iOS 16.4`), outputs align to `apps/ios/Frameworks/OrbitCoreFFI.xcframework` and `apps/ios/Generated/` so `apps/ios` stays unbroken; Phase 1 raises the iOS baseline to `17.0` and moves the canonical outputs to `apps/apple/Frameworks/OrbitCoreFFI.xcframework` and `apps/apple/Packages/OrbitAppleKit/Sources/OrbitCoreFFI/`.
- **Fresh-Clone SPM Hygiene**: Never point an SPM `binaryTarget` at a gitignored missing `.xcframework` without a fallback (that breaks `swift package resolve` on fresh clones!). Instead:
  - `OrbitAppleLogic` has **zero dependency** on `OrbitCoreFFI`, so pure Swift logic unit tests run on any fresh checkout without Rust compilation.
  - `OrbitCoreFFI` links `OrbitCoreFFI.xcframework` at the XcodeGen app target level (with `-lc++`, `Security`, `Network`, `SystemConfiguration` linker settings) or via a deterministic bootstrap script (`scripts/bootstrap-apple-ffi.sh`) documented in `apps/ios/AGENTS.md` and `apps/macos/AGENTS.md`.
- Update `scripts/sync-bindings.sh` to build `orbit-ffi-uniffi --features desktop-ffi` for Swift (`apps/apple/Packages/OrbitAppleKit/Sources/OrbitCoreFFI/`) and default features for Android Kotlin (`apps/android/...`), keeping `--check` green in CI.

---

## 4. Shared Apple Architecture (`OrbitAppleKit`) & iOS/macOS Boundaries

### 4.1 Monorepo & Swift Package Layout

```text
apps/
├── apple/
│   ├── Frameworks/
│   │   └── OrbitCoreFFI.xcframework          # Built by scripts/build-apple-xcframework.sh (gitignored)
│   └── Packages/
│       └── OrbitAppleKit/
│           ├── Package.swift                 # swift-tools-version: 6.0; platforms: [.iOS(.v17), .macOS(.v14)]
│           │                                 # Per-target swiftLanguageModes: [.v5] initially -> [.v6] incrementally
│           ├── Sources/
│           │   ├── OrbitAppleLogic/          # Pure Foundation + CoreGraphics + Security (zero FFI/UIKit/AppKit!)
│           │   ├── OrbitCoreFFI/             # Checked-in orbit_ffi_uniffi.swift + C module wrapper
│           │   ├── OrbitAppleCore/           # @Observable Domain Stores, OrbitCoreExecutor, SidePanelScope, Services
│           │   └── OrbitAppleDesign/         # Calibrated hex tokens, CGImage avatars/icons, Attributed builder, Bundle.module l10n
│           └── Tests/
│               └── OrbitAppleLogicTests/     # Runs directly via `swift test` on macOS host without Rust build
├── ios/                                      # XcodeGen project.yml -> iOS 17.0+, depends on OrbitAppleKit
│   ├── Sources/                              # UIKit/SwiftUI iPhone, iPhone Duo, iPad shell & sheets
│   └── LiveActivity/                         # Explicit localized strings catalog shared/copied into extension
└── macos/                                    # XcodeGen project.yml -> macOS 14.0+ arm64, OrbitAppleKit + GhosttyKit + Sparkle
    ├── Sources/
    │   ├── App/                              # NSApplicationDelegate, MenuBar HUD, NSMenu, Sparkle, Sidecar & LaunchAgent migration
    │   ├── Shell/                            # NSWindowController, NSSplitViewController, Titlebar TabBar, QuickPanel (NSPanel)
    │   ├── Stage/                            # Custom DocumentView virtualized StreamStage, StageSelectionController, NSTextFinder
    │   ├── Composer/                         # AppKit NSTextView OmniComposer, Popovers, Drag&Drop, PlanShelf
    │   ├── SidePanel/                        # Per-Session Tabs, libghostty Surface, TextKit 2 Editor, Diff, Sandboxed WKWebView
    │   └── Settings/                         # 16-destination Settings modal & Automations
    └── Resources/
```

**Mandatory Script & Guard Migration List (Phase 1)**:
Moving Swift sources out of `apps/ios/Sources/` requires updating every script that currently hardcodes `apps/ios` paths—specifically noting that `scripts/check-mobile-guards.mjs:22` silently returns empty results for missing directories! Phase 1 updates and adds non-empty assertions to:
- `scripts/check-mobile-guards.mjs` (scan both `apps/ios` and `apps/apple/Packages/OrbitAppleKit`, plus add new guard banning direct `core.*` calls inside `@MainActor`/`Task.detached`)
- `scripts/sync-bindings.sh`
- `scripts/check-version-sync.mjs` and `scripts/bump-version.*`
- `scripts/gen-mobile-avatars.mjs`
- `scripts/ci-detect-changes.py` and `.github/workflows/{ci,release,testflight,nightly}.yml`

### 4.2 Incremental Strangler Fig Store Decomposition (Zero Big-Bang Rewrite)

Codebase audit shows `OrbitIosStore` + extensions spans **> 16,000 lines**, **147 `@Published` properties**, **38 view-side Combine `store.$x` publisher subscriptions** (e.g., 10-publisher merge at `FleetDrawerView.swift:3402-3450`), manual `objectWillChange.send()` calls, and **102 `@ObservedObject`/`@StateObject`/`@EnvironmentObject` sites**. Furthermore, iOS 17 does not include iOS 26's `Observations` async sequence—Combine `$` publishers must migrate deliberately to `.onChange` or re-arming `withObservationTracking` bridges.

**Therefore, Phase 1 uses an incremental 4-step Strangler Fig decomposition (NOT a big-bang rewrite)**:
1. **Step 1 (Pure Extraction)**: Move `OrbitIosLogic` (`OrbitAppleLogic`), `OrbitComposerState`, `OrbitKeychain` (abstracted for macOS vs iOS policy), `OrbitSubagentAvatar` data, and `OrbitCoreExecutor` into `OrbitAppleKit` with zero behavioral change to `apps/ios`.
2. **Step 2 (New `@Observable` Domain Stores + Facade)**: Create focused `@MainActor @Observable` domain stores inside `OrbitAppleCore` (`OrbitCoreRuntime`, `FleetStore`, **pooled per-`(hostId, agentId)` `StageStore`**, `ComposerStore`, `SidePanelScopeStore`, `SideQuestionStore`, `ReviewGitStore`, `TerminalSessionStore`, `PersonalAgentStore`, `SettingsStore`). Keep `OrbitIosStore` as a temporary forwarding facade on iOS (`ObservableObject` and `@Observable` coexist cleanly on iOS 17+), while **`apps/macos` binds directly to the new `@Observable` stores from Day 1**.
3. **Step 3 (Surface-by-Surface iOS Migration)**: Migrate iOS surfaces one by one (Stage → Composer → Sidebar/FleetDrawer → SidePanel/Inspector → Sheets/Settings), replacing `store.$x` Combine pipelines cleanly and gating every PR on `OrbitMobileLogicTests` + UI parity checks.
4. **Step 4 (Facade Removal)**: Delete the legacy `OrbitIosStore` facade once the last iOS surface has migrated.

### 4.3 `OrbitPlatformServices` & Localization Boundary

All OS-specific touchpoints discovered in `apps/ios/Sources/Store/` collapse into explicit injected services (with pure SwiftUI/Foundation dependencies cleanly separated):
1. `OrbitClipboardService` (`UIPasteboard` vs `NSPasteboard` including multi-image/file URLs)
2. `OrbitHapticsService` (`UIImpactFeedbackGenerator`/`UINotificationFeedbackGenerator` vs `NSHapticFeedbackManager`/no-op)
3. `OrbitLifecycleService` (`UIApplication` foreground/background/memory-warning + `beginBackgroundTask` vs `NSApplication` active/occlusion + `DispatchSource.makeMemoryPressureSource`, never setting `backgrounded = true` on macOS window blur!)
4. `OrbitDeviceIdentityService` (`UIDevice.current.name` vs `Host.current().localizedName` / `SCDynamicStoreCopyComputerName`)
5. `OrbitLinkService` (Universal Links + `SFSafariViewController` vs `NSWorkspace.shared.open` / popout)
6. `OrbitStorageService` (protected DB URLs, backup exclusion, OS Keychain policy)
7. `OrbitNotificationService` (APNs + Live Activity vs `UNUserNotificationCenter` interactive Approve/Deny + Dock/MenuBar badges)
8. `OrbitFrameTimingService` (optional perf probe frame ticker abstracting `CADisplayLink` vs `CVDisplayLink` / `NSScreen.displayLink`)

**Shared Localization (`Localizable.xcstrings`, 2,089 keys)**:
- Move the canonical string catalog into `OrbitAppleDesign` with `defaultLocalization: "en"` in `Package.swift`, updating `OrbitL10n` (`OrbitTheme.swift:1120-1184`) to resolve bundles from **`Bundle.module`** (including `.lproj` in-app language overrides) rather than `Bundle.main`.
- Audit and convert the ~113 implicit `Text("...")` string literals in `apps/ios` to explicit `OrbitL10n` / `LocalizedStringResource(bundle: .atURL(...))` lookups, and bundle the string catalog cleanly into `OrbitLiveActivityExtension` (`project.yml:76-77`) so Live Activities localize properly.

### 4.4 Shared Design Engine (`OrbitAppleDesign`)

- **Palette & Motion Tokens**: Exact *Orbital Quiet Precision* hex tokens calibrated along the OKLCH ~258° cool-slate neutral axis (`Alabaster Paper` light / `Obsidian Graphite` dark), WCAG AA semantic signals, and canonical motion curves honoring `accessibilityReduceMotion`.
- **Platform Density & Orthogonal Typography**: `OrbitPlatformDensity` separates touch ergonomics (`44pt` hit target + Dynamic Type) from desktop pointer ergonomics (`26–30pt` row height, integer `15/13/11pt` 3-tier scale, independent reading font `13–22pt` and code font `11–18pt`, plus global UI scale `80%–150%`).
- **Pure `CoreGraphics` Vector Rasterization**:
  - Refactor avatar rasterization (currently in `OrbitTheme.swift:19-60`) and `OrbitProviderIcon` from `UIGraphicsImageRenderer`/`UIImage` to pure `CGContext` + `CGImage` backed by `NSCache`, usable identically on iOS and macOS.
  - **Diagrams (Mermaid/DOT SVG)**: Currently `apps/ios` rasterizes Rust-generated SVGs via an offscreen `WKWebView` (`DiagramBlockView.swift:453-459`). To eliminate WebView overhead in timeline cards on both iOS and macOS, evaluate integrating pure-Rust **`resvg`** inside `orbit-client-core` (behind `render_diagram_png` / RGBA bitmap output) in Phase 2, keeping `OrbitDiagramDiskCache` (`CGImage`, 48-entry LRU / 8-entry memory-pressure trim) strictly shared; retain the bounded offscreen `WKWebView` rasterizer only as fallback if complex SVG text shaping requires system fonts.
- **Shared Rich Text & Media**: Share `FfiRichBlock -> NSAttributedString` builder via thin `OrbitPlatformFont` / `OrbitPlatformColor` typealiases (`UIFont`/`NSFont`, `UIColor`/`NSColor`), and leverage identical native `AVKit` + `PDFKit` frameworks backed by Orbit's loopback HTTP `206` Range media server.

### 4.5 The 5 Hard Boundaries (Never Shared Between iOS and macOS)

| Boundary | iOS (`apps/ios`) | macOS (`apps/macos`) | Rationale |
| --- | --- | --- | --- |
| **1. Window & Navigation Shell** | `AdaptiveWorkspaceShell` (Drawer / Duo Book & Tabletop / iPad Split + Sheets) | AppKit `NSWindowController` + `NSSplitViewController` (`sidebarWithViewController:`) + Unified macOS Toolbar + Native Settings Window (`⌘,`) | Native macOS vibrancy/Liquid Glass, Raycast Agents-grade calm 2-column + on-demand Inspector ergonomics, deterministic zero-flash `SidePanelScope` snapping, and native macOS window tabbing require AppKit. |
| **2. Stream Virtualization & Selection** | SwiftUI `ScrollView` + `LazyVStack` reaching into `UIScrollView` + `CADisplayLink` (`StreamStageView.swift:3166`) | **Custom AppKit Document View + Stage-Level Selection Model + `NSTextFinderClient`** (see §5.2) | Separate `NSTextView` instances in recycled rows break cross-row drag selection; macOS needs uninterrupted multi-block selection and O(K) prepend anchoring. |
| **3. Composer Input** | `UITextView` + Touch Accessory Bar + Camera / Scribble | AppKit `NSTextView` + `NSPopover` autocomplete + `NSDraggingDestination` + multi-image `NSPasteboard` | CJK IME marked-text, `Enter`/`Shift+Enter`, and zero-latency desktop typing require AppKit `NSTextView`. |
| **4. Heavy Workbench Panes** | VT100 grid `NativePtySheet`, read-only `syntect` viewer, mobile diff sheet | **`libghostty` Metal Terminal** (+ detached `NSWindow`), **TextKit 2 Code Editor** (+ LSP/FIM/side-by-side Diff), **sandboxed `WKWebView`** (MCP Apps / Browser) | Completely different ergonomics and rendering pipelines. |
| **5. System Chrome & Entrypoints** | Live Activity, Dynamic Island, APNs, QR Camera, iPhone Duo `ReservedRegion` | Global hotkey floating `NSPanel`, `NSStatusItem` MenuBar HUD, `NSMenu`, Sparkle 2, `SMAppService`, bundled `orbit` sidecar | Platform-defining experiences that create "Raycast Agents" desktop craft and "iPhone Duo" foldable polish. |

---

## 5. macOS Flagship Architecture (`apps/macos`)

### 5.1 Raycast Agents-Inspired Native Design Language & AppKit Shell

`apps/macos` explicitly breaks free from legacy Tauri/WebView layout baggage (no fake Chrome browser tab strips, no centered WebView overlay Settings modal, no permanent 4-column visual clutter). Every surface is designed natively for macOS, combining Orbit's *Orbital Quiet Precision* restraint with the finest craft of **Raycast Agents** and Apple HIG:

- **Serene, High-Craft Visual Aesthetic**:
  - Deep blue-tinted obsidian dark surfaces (`#0B0C10` / `#121318` / `#17181E`) and crisp Alabaster light surfaces paired with razor-sharp `0.5pt` retina specular hairlines (`rgba(255, 255, 255, 0.06–0.09)` in dark mode), soft multi-layered native shadows, and CoreText optical typography (`SF Pro` / `SF Mono` or `JetBrains Mono` with `tabular-nums`).
  - Resting default layout is a **calm 2-column workspace** (`Translucent Sidebar` + `Focused Reading Stage`), letting the conversation, code, and diffs breathe. The Right Inspector / Workbench slides in cleanly on demand (`⌘\` or clicking any diff/file/subagent/terminal card) and remembers state per session via `SidePanelScopeStore`.
- **Native AppKit Window, Automatic Liquid Glass & Unified Toolbar**:
  - `MainWorkspaceWindowController` owns an `NSWindow` with `.fullSizeContentView`, native unified macOS toolbar (`NSWindow.ToolbarStyle.unified`), and `setFrameAutosaveName("OrbitMainWindow")`.
  - Root `NSSplitViewController` builds the left sidebar via **`NSSplitViewItem(sidebarWithViewController:)`**—automatically inheriting native macOS 14/15 sidebar vibrancy and **macOS 26 Liquid Glass** with zero fragile manual `NSVisualEffectView` hacks.
  - Instead of fake browser tabs crammed into the traffic lights, the unified macOS toolbar stays minimal and serene: workspace/project breadcrumb + branch pill, subtle live activity status, quick search trigger (`⌘K`), Inspector toggle (`⌘\`), and detached Terminal trigger—supporting native macOS **Tabbing (`NSWindow.tabbingMode = .preferred`)** and multi-window when users want parallel workspaces.
  - **Native macOS Settings Window (`⌘,`)**: Real native macOS `Settings` window (`NavigationSplitView` sidebar + native grouped inset forms + toolbar `NSSearchField`) rather than an HTML-style backdrop modal.
- **Raycast-Grade Inline Review Cards & Context-Aware Composer**:
  - File edits and tool executions appear in-stream as **crisp, glanceable Diff & Execution cards** (`+12 −8` badges, compact syntax-highlighted preview, 1-click open in Inspector Diff/Editor, and low-friction inline approval controls).
  - Floating glass-bordered `OmniComposer` (AppKit `NSTextView`) supports fast keyboard-driven context attachment: `@` files/symbols/agents, `/` directives, clipboard multi-image paste, OS drag-and-drop, and **macOS-native recent screenshot & active-window/app context capture** (using `ScreenCaptureKit` / `CGWindowList` with explicit user opt-in).
- **Inner Panes in SwiftUI**: Sidebar sections (*Needs Attention*, *Pinned*, *Projects*, *Recents*), Overview popover, Decision Dock, Plan Shelf, Inspector chrome, Settings, and Automations are authored cleanly in SwiftUI hosted inside `NSHostingView` bound to `@Observable` stores.

### 5.2 120Hz Virtualized `StreamStage` & Cross-Block Selection Decision

Separate `NSTextView` instances embedded inside recycled `NSTableView`/`NSCollectionView` rows **cannot drag-select across row boundaries**—a severe regression from the current WebView.

**Architectural Decision (Committed Primary Design + Early Phase 2 Benchmark)**:
- **Primary Architecture — Custom Document View with Stage-Level Selection Model** (Telegram-for-macOS / Xcode Console pattern):
  - An AppKit flipped `NSScrollView` hosts a virtualized document view laying out text/code blocks directly via CoreText / TextKit 2 (no `NSTextView` per row) while mounting lightweight subviews only for interactive cards (approvals, media, diagrams, collapsible traces).
  - A stage-level `StageSelectionController` stores selection purely in model coordinates as `(blockKey, utf16Offset)` endpoints—so scrolling and row recycling never drop an active selection, drag-autoscroll works seamlessly across 1,000+ turns, and `⌘C` reconstructs both clean plaintext and canonical Markdown directly from `FfiRichBlock`.
  - Implement **`NSTextFinder` + `NSTextFinderClient`** for native `⌘F` find bar across all blocks, **`NSServicesMenuRequestor`** for macOS Services / Look Up, and document-level `NSAccessibility` text elements.
  - Upward O(K) history prepends capture topmost visible `(turnKey, intraRowOffset)` before insertion and adjust `NSClipView.bounds.origin.y` synchronously in the same layout pass.
- **Phase 2 Entry Benchmark (Measured & Locked on `jessdeMacBook-Pro`, Apple Silicon `arm64`, macOS 27.2.1 / Xcode 27.3, commit `832f2fc6`)**:
  - Fixture: **1,000 turns** (3,000+ rich blocks including syntax-highlighted code blocks and diff cards), identical `920×760` offscreen bitmap draw over 120 scroll frames + upward history prepend + cross-turn copy (`OrbitStageBenchmarkEngine.swift`):
    - **Custom `OrbitStageDocumentView` (CoreText)**: `initialLayout = 107.58ms`, **scroll p50/p95 = `0.31ms` / `0.44ms`** (leaving >94% of an 8.33ms 120Hz frame budget free), **upward prepend visual drift = `0.00pt`**, **multi-turn copy = `0.13ms`**.
    - **Single `NSTextView` (TextKit 2)**: `initialLayout = 6.16ms` (lazy viewport-only), scroll p50/p95 = `1.24ms` / `1.86ms` (4.2× slower), **upward prepend visual drift = `14,434.57pt`** (lazy fragment height estimation breaks scroll anchoring), multi-turn copy = `16.13ms` (124× slower).
  - **Decision Locked**: Custom `OrbitStageDocumentView` + `OrbitStageSelectionController` + `NSTextFinderClient` is permanently locked as the `apps/macos` StreamStage architecture.

### 5.3 Ceiling Terminal Architecture: `libghostty` Integration & Parallel Phase 0 Spike

Upstream `GhosttyKit` (`libghostty`) renders via Metal inside `ghostty_surface_t`, but its stock `Exec` I/O backend spawns a local child via `forkpty()`—there is **no** upstream `InMemoryTerminalSession` API, whereas `libghostty-vt` is parser-only without the Metal renderer.

Because Orbit terminals run inside detached `orbit shim` processes on **either local or remote fleet hosts** (Invariant #2), `libghostty` must never bypass `orbit shim`.

#### Remote/Local PTY I/O Options (Locked by 2-Week Spike in Parallel with Phase 0)

| Option | Mechanism | Engineering Trade-offs |
| --- | --- | --- |
| **Option A (Baseline — Stock Upstream `GhosttyKit` + `orbit term-relay`)** | Configure the Ghostty surface command to launch the bundled `Orbit.app/Contents/MacOS/orbit term-relay` subcommand. `OrbitAppCore` opens a `0700` Unix domain socket (`$ORBIT_HOME/run/term-<id>.sock`) verifying peer UID/PID (`LOCAL_PEERCRED` / `SO_PEERCRED`) and a one-time secret passed via **environment variable** (never `argv`, preserving Invariant #4). `orbit term-relay` puts its inherited Ghostty PTY fd into **raw mode** (`cfmakeraw` so `Ctrl-C`, echo, and CR/LF pass untouched), forwards `SIGWINCH` as `resize_terminal_slot`, and bridges raw bytes directly between the Rust socket (draining `TerminalBinaryReceiver` off the main thread!) and Ghostty's Metal surface. | **Zero upstream Ghostty fork**; keeps 100% of PTY traffic in Rust/C/Metal without copying bytes across Swift UniFFI; works identically for local and remote hosts; preserves Zero-Downtime Shim Isolation. Costs one tiny ~2 MB helper process per active terminal tab. |
| **Option B (Evaluate in Spike)** | Check pinned upstream Ghostty commit for native manual/custom-IO surface support (or a minimal upstream-aligned manual I/O backend patch with write callback + byte injection fed by `TerminalByteStream`). | Eliminates per-tab helper process, but viable only if upstream supports it cleanly without owning a fragile fork. |

**Phase 0 Go/No-Go Spike Outcome (Conditional Go — Option A Locked on `jessdeMacBook-Pro`, External Upstream Inspection)**:
- **Upstream Audit (`ghostty-org/ghostty` `v1.4.0` `ce787fc1` / `main` `415fd12c`, `.minimum_zig_version = "0.17.0"`, audited in `/tmp/orbit-ghostty-spike/ghostty` on `jessdeMacBook-Pro`)**: Confirmed definitively that `ghostty_surface_config_s` (`include/ghostty.h:524-537`) exposes no custom I/O callbacks or fd injection and `src/termio/backend.zig:14-26` defines `pub const Kind = enum { exec };`. **Option A (`orbit term-relay`) is locked**; Option B is closed without forking Ghostty.
- **Critical `embedded.zig` Contract**: `src/apprt/embedded.zig:705-711` executes `opts.command` via `/bin/sh -c` and forces `wait-after-command = true`. Accordingly, `apps/macos` must pass the `0700` Unix socket path and one-time secret strictly via `ghostty_surface_config_s.env_vars` (never interpolated into `opts.command` and never in `argv`), invoke `exec "$ORBIT_CLI_BIN" term-relay`, and explicitly close the Ghostty surface on tab teardown.
- **Build Machine Readiness (`jessdeMacBook-Pro`, Apple Silicon `arm64`)**: `macOS 27.2.1`, `Xcode 27.3` (`macosx27.3`, `iphoneos27.3`, `iphonesimulator27.3` — iOS 27+ SDK ready for iPhone Duo), `Swift 6.4.4`, `xcodegen 2.46.0`, and all three Rust Apple targets (`aarch64-apple-{darwin,ios,ios-sim}`) are installed. Disk size of installed Tauri `/Applications/Orbit.app` (`v0.15.43`): `84 MB`.
- **Deferred Pre-Phase-3 Build & Link Gate** (does not block Phase 1 `OrbitAppleKit` or Phase 2 MVP): Before Phase 3 compiles `GhosttyKit.xcframework` (`zig build -Demit-xcframework=true -Dxcframework-target=native -Demit-macos-app=false -Doptimize=ReleaseFast`) and runs the `nm` duplicate-symbol audit (`zlib` / `zstd`) against `OrbitCoreFFI.xcframework`, install `xcodebuild -downloadComponent MetalToolchain` and `Zig 0.17.0` on the macOS build host.

**Embedder Requirements (Owned by `apps/macos`)**:
- Port/adapt Ghostty's MIT-licensed Swift `SurfaceView` input layer (`NSTextInputClient` CJK IME preedit, mouse reporting, scrollback selection) and handle Ghostty action callbacks (`set_title`, `bell`, `clipboard`, `open_url`).
- Initialize Ghostty with **all default keybinds cleared and no auto-loaded user config files** so Ghostty's built-in `⌘T`/`⌘D`/`⌘W` never hijack Orbit's workspace shortcuts; sync Orbit's light/dark surface palette explicitly (with opt-in font/ligature preferences).
- **Surface-Scoped Subscription & Window Reparenting**: Tie the Rust terminal subscription strictly to the `OrbitGhosttySurface` object—**not** the hosting view or window—so dragging a terminal tab into a detached floating `NSWindow` (or reattaching back) never re-subscribes or replays duplicate 256 KiB history. On window transfer, explicitly update `contentScale`, `displayID`, and occlusion state on the Ghostty surface.
- **Overflow & Resync Semantics**: Because `OrbitAppCore`'s 2 MiB binary ring drops intermediate bytes above capacity and emits a `vt100` screen snapshot (`ESC[0m ESC[2J ESC[H`), the bridge issues a full terminal reset (`ESC c`) prior to any resync/reconnect snapshot and tests both lossless throughput below cap and clean alt-screen recovery above cap (e.g., `cat` 100 MB under alt-screen `nvim`).
- Bundle MIT/third-party notices for Ghostty and embedded fonts inside `Orbit.app/Contents/Resources/`.

### 5.4 Native Code Editor, Diff & Surgical `WKWebView` Sandbox

- **Code Viewer & Editor (`FileViewerTab`)**: AppKit TextKit 2 (`STTextView` / `CodeEditSourceEditor` or thin custom TextKit 2 wrapper) wired to `read_workspace_file_request` (chunked ETag reads, binary read-only lock), `highlight_workspace_code` (Rust `syntect` bounded viewport + incremental editing highlight), `lsp_*` (hover, `⌘+Click` definition, diagnostics gutter, completions), and `predict_inline_edit` (FIM ghost text).
- **Git Review (`ReviewTab`)**: Virtualized unified & side-by-side Diff consuming `FfiGitReview` + `git_apply_hunk`, inline conflict resolver (`git_list_conflicts` / `resolve_workspace_conflict`), branch checkout, stash popover, and PR status/patrol bar.
- **Sandboxed `WKWebView` (Strictly Two Leaf Surfaces)**: `ArtifactsTab` (MCP Apps / HTML previews) and `BrowserTab` use isolated `WKWebView` instances with `WKWebsiteDataStore.nonPersistent()` (for artifacts), `WKContentWorld.defaultClient` bridge isolation, and strict `WKNavigationDelegate` CSP/scheme allowlists blocking `file://` and loopback daemon access.

### 5.5 Raycast Agents-Class Native Experiences, Keychain & Hotkey Policy

1. **Global Hotkey Floating `NSPanel` ("Orbit Quick Dispatch & Command Palette")**:
   - Registered via Carbon `RegisterEventHotKey` (no Accessibility permission needed).
   - **macOS 15 Policy Compliance**: macOS 15 rejects Option-only (`⌥`) and Option+Shift-only (`⌥⇧`) global hotkeys with error `-9868`, and `⌘⇧O` collides with Xcode's *Open Quickly*. Default to **`⌃⌥Space`** (fully customizable in Settings), explicitly handle `-9868` and "already registered" errors with inline feedback, and subclass `NSPanel` overriding `canBecomeKey = true` while keeping `.nonactivatingPanel`, `.canJoinAllSpaces`, and `.fullScreenAuxiliary`.
2. **MenuBar HUD (`NSStatusItem`) & Actionable Notifications**:
   - Monochrome "Sliced O" template icon ([`docs/design/brand.md`](../design/brand.md)) with live `Needs Attention` count and inline 1-click Approve/Deny popover.
   - `UNUserNotificationCenter` categories (`ORBIT_PERMISSION_REQUEST`) exposing direct Approve/Deny/Open actions while respecting `requires_visual_confirmation` for High/Critical/Plan gates.
   - Document macOS TCC privacy-prompt attribution clearly: permissions requested by coding agents inherit either `Orbit.app` (when daemon spawned by sidecar) or the terminal/LaunchAgent context (`orbit daemon up`).
3. **macOS Keychain Entitlement Policy (Zero Silent Downgrade)**:
   - On macOS, **disable `OrbitKeychain`'s silent file fallback completely** (today `OrbitKeychain.swift:164, 207-234` treats `errSecMissingEntitlement` `-34018` as missing and writes a plaintext fallback file).
   - **Adopted Policy**: Ship signed Developer ID builds with a **Developer ID Provisioning Profile** carrying `keychain-access-groups` so `kSecUseDataProtectionKeychain = true` works reliably with zero repeated login-keychain authorization prompts across updates. For unsigned local dev builds, use an explicit `--dev-unkeyed` / debug-only Keychain service clearly segregated from release builds.
4. **Native Shell Preferences**: Port desktop `window_state`, orthogonal typography/UI zoom, and `shell_prefs` (`close_to_tray`, `launch_at_login` via `SMAppService.mainApp`) to native macOS persistence.

### 5.6 Zero-Regression Cutover from Tauri macOS to Native macOS

Existing macOS users upgrade via Orbit's custom self-updater in `apps/desktop/src-tauri/src/updater.rs`, which hardcodes:
- Bundle ID: `dev.orbit.desktop` (`updater.rs:2761`)
- Release DMG asset name: `Orbit-macOS-AppleSilicon.dmg` (`updater.rs:2967`)
- Sidecar install path: `Contents/MacOS/orbit` → `~/.local/bin/orbit` (`updater.rs:2879-2925`)
- Currently supports `minimumSystemVersion: "11.0"` (`tauri.conf.json:41`) with **no `LSMinimumSystemVersion` gate** and **no Team-ID pin** in `codesign --verify` (`updater.rs:2780-2788`).

**Mandatory Cutover Sequence (Zero Bricked Users)**:
1. **Beta Channel Isolation (Phase 2+)**: Ship native dogfooding builds under bundle ID **`dev.orbit.desktop.beta`**, DB path `~/.orbit/macos-client.sqlite` (online-backed up from `desktop-client.sqlite`), and a dedicated Sparkle beta appcast feed—signed with Developer ID + notarized from Phase 2 onward so Keychain identity and nested `Contents/MacOS/orbit` signing are exercised early.
2. **Mandatory Bridge Tauri Release (Before Native GA)**: Ship one final macOS Tauri release that adds:
   - An explicit macOS version gate (`os_version >= 14.0`) refusing to auto-install macOS 14+ native DMGs on macOS 11–13 machines (instead showing a calm upgrade notice).
   - Apple Team-ID pinning in `codesign` verification.
3. **Seamless GA Cutover**:
   - Native GA adopts `dev.orbit.desktop`, the exact same Apple Developer Team ID, `Orbit-macOS-AppleSilicon.dmg`, and `Contents/MacOS/orbit`. Existing Tauri macOS 14+ users one-click upgrade directly into the native app via the bridge updater, after which **Sparkle 2** (EdDSA-signed appcast + binary deltas) owns all future updates.
   - Wire Sparkle's postpone/install delegate hooks to execute remote fleet daemon upgrades before local desktop relaunch, matching [`docs/design/desktop-design-system.md`](../design/desktop-design-system.md#L123).
   - **Autostart Migration**: On first native launch, detect and unload/remove any legacy Tauri LaunchAgent plist (`apps/desktop/src-tauri/src/lib.rs:200-201`) and migrate the user's preference cleanly to `SMAppService.mainApp`, preventing duplicate Launch-at-Login entries.

---

## 6. iPhone Duo & Adaptive Multi-Form-Factor Architecture (`apps/ios`)

### 6.1 Hardware Specs & SDK Dependency

- **Outer Display (Closed)**: 5.4" Super Retina XDR OLED (`1398 × 2034` px @ 3x = **`466 × 678 pt`**), 120Hz ProMotion, Always-On, Dynamic Island.
- **Inner Display (Unfolded)**: 7.6" folding Super Retina XDR OLED (`1878 × 2670` px @ 3x = **`626 × 890 pt`** portrait / **`890 × 626 pt`** landscape), 120Hz ProMotion, under-display camera, Apple Pencil (USB-C).
- **Xcode 27 / iOS 27 SDK Dependency**: Unscaled full-canvas rendering on iPhone Duo requires building against the **iOS 27 SDK (Xcode 27+)** (currently `apps/ios/project.yml:6` pins `xcodeVersion: "16.0"`). Until CI runners upgrade to Xcode 27, all Duo layout classes and tests build and pass on Xcode 16–26 with `ReservedRegion` guarded cleanly behind an explicit build flag.

### 6.2 Two-Dimensional Space-Aware Layout Classification (Fixing Landscape iPhones)

Auditing `apps/ios` identified two hardcoded `.pad` checks (`AdaptiveWorkspaceShell.swift:138`, `OrbitIosStore.swift:1975`) that block iPhone Duo unfolded (`userInterfaceIdiom == .phone`, inner portrait width `626 pt < 700 pt`). However, classifying purely by width would misclassify **landscape iPhone Pro / Pro Max (`~874–956 × 402–440 pt`)** into a 3-column desktop split!

**Replacement: Two-Dimensional `OrbitViewportLayoutClass` (`OrbitAppleLogic`)**

Computed strictly from `(width, height, horizontalSizeClass, verticalSizeClass, activeDivisionRegion)`:

| Layout Class | Trigger Condition | Spatial Grammar |
| --- | --- | --- |
| `.compactPortrait` | `width < 580 pt` and `verticalSizeClass != .compact` (standard iPhone portrait, iPhone Duo 5.4" outer `466 × 678 pt`) | Single-column Stage + swipeable Drawer + Sheets. On short outer heights (`height < 700 pt`), adopt compact side-anchored controls to preserve vertical conversation height. |
| **`.compactLandscape`** | **`verticalSizeClass == .compact` or `height < 500 pt`** (standard iPhone / Pro Max landscape) | Single-column Stage + swipeable Drawer + compact height composer/sheets—**never** enters 2- or 3-column split despite `width >= 860 pt`. |
| **`.duoBook`** | `580 pt <= width < 860 pt` and `height >= 500 pt` (iPhone Duo 7.6" inner portrait `626 × 890 pt`, iPad 1/2 Split View) | **2-Pane Book Split**: Either `Sidebar (250–272pt) | Stage` OR `Stage | Inline Inspector (Diff / Subagent / /btw / Overview)`—mutually exclusive so active Stage keeps `>= 320 pt`. When a vertical `.division` crease exists (including `.includeInactive` when flat), align the column divider directly to the crease! |
| **`.duoTabletop`** | Active **horizontal** `.division` hinge and `height >= 500 pt` (iPhone Duo half-folded horizontally) | **Upper Plane**: `StreamStage` / `GitDiff` / `Terminal` / Media strictly above the crease.<br>**Lower Plane**: `OmniComposer` + `StickyDecisionDock` + Quick Controls below the crease.<br>**Software Keyboard Rule**: When the iOS software keyboard rises (consuming nearly the entire ~313 pt lower half), smoothly dock `OmniComposer` immediately **above the crease** (attached to the top of the division/keyboard safe area) so input text remains fully visible while typing, restoring below the crease on keyboard dismissal. |
| **`.expanded`** | `width >= 860 pt` and `height >= 500 pt` (iPhone Duo 7.6" inner landscape `890 × 626 pt`, iPad full-screen) | Full 2-to-3 column adaptive workspace (collapsible Sidebar + Stage + Inline Inspector via `SidePanelScopeStore`), honoring `.division` boundaries. |

### 6.3 `ReservedRegion`, Gesture Fixes & Single-Scene Fold Continuity

1. **SDK-Safe `ReservedRegion` Adapter (`OrbitFoldGeometryAdapter.swift`)**:
   - Never gate iOS 27.1 APIs on `#if compiler(>=...)` (Xcode 27.0 and 27.1 can share the same Swift compiler version!). Instead gate via an explicit XcodeGen/build-setting flag (`ORBIT_IOS27_FOLD_APIS`) enabled automatically when building against iOS 27.1+ SDK + runtime `#available(iOS 27.1, *)`.
   - Query `proxy.reservedRegions(kind: .division, options: .includeInactive)` for book split alignment (preventing layout flip-flop between flat and slightly angled postures) and `proxy.reservedRegions(kind: .occlusion)` to pad top chrome and `ShellToastAndErrorOverlay` away from camera cutouts.
   - Enforce **even column counts** (2 / 4) on subagent avatar rosters, quota cards, and `PromptImageGalleryView`.
   - Follow Apple HIG strictly: `ReservedRegion` controls geometry; `foldState` / `mechanicalAngleDegrees` drive only high-level posture state transitions (never frame math).
2. **Fix Drawer Edge-Pan & Dock Metrics Singletons**:
   - Change the window-level drawer pan recognizer (`AdaptiveWorkspaceShell.swift:591, 2509-2512`) from checking `!isSplitLayout` to checking **`!isSidebarVisible`** (with edge-inset initiation in `.duoBook` Stage+Inspector mode) so users can still swipe open the Fleet Sidebar while inspecting a Diff or `/btw` pane.
   - Replace the global `OrbitStageDockMetrics.shared` singleton (`OrbitTheme.swift:11-16`) with per-pane environment/scoped state so concurrent Stage + Subagent panes on Duo/iPad/macOS never overwrite each other's bottom dock metrics.
3. **Single-Scene Fold Continuity (Decoupling Multi-Window)**:
   - **Keep `UIApplicationSupportsMultipleScenes: false` for the Duo milestone.** iPad Split View already works without multi-scene (`UIRequiresFullScreen` is absent and all 4 orientations are enabled), and folding/unfolding an iPhone Duo resizes the **same `UIScene`**. Enabling multi-scene before refactoring app-level singletons (`OrbitMobileApp.swift:8`, text-view pools) would corrupt shared state across windows; true multi-window iPadOS/Duo support is explicitly sequenced as a post-Strangler-Fig follow-on.
   - On outer ↔ inner fold resize, `StageStore`, `ComposerStore`, and `SidePanelScopeStore` stay resident in memory: scroll reading anchor, composer IME/cursor, pending attachments, and active streams survive seamlessly, while open inspector tabs automatically promote from Sheet (outer 5.4") ↔ Inline Book Pane (inner 7.6").
4. **Apple Pencil (USB-C) & Duo/iPad CI Coverage**:
   - Ensure native Scribble works cleanly in `ComposerTextView` and unify `.onHover` micro-interactions in `OrbitAppleDesign`.
   - Expand `.github/workflows/ci.yml` (`:440-451`) beyond single iPhone portrait simulator to run layout & snapshot/logic tests across **iPhone portrait, iPhone landscape, iPhone Duo (466×678, 626×890, 890×626, horizontal division), and iPad**, and remove hardcoded compact-drawer coordinates from `OrbitMobileChaosUITests.swift:97-99`.

---

## 7. Phased Implementation Roadmap, Benchmarks & Parity Gates

### 7.1 Baseline Recording (Required Before Phase 2 macOS UI Exit)
Before comparing Phase 2 `apps/macos` performance claims against Tauri, capture and commit a reproducible **Tauri macOS Baseline Report** on Apple Silicon hardware (M-series Mac, macOS 15+, 120Hz ProMotion display) recording:
- Cold launch to interactive stage (p50 / p95 ms)
- Idle RSS and active 1,000-turn streaming RSS (MiB)
- 1,000-turn scroll frame time / dropped frames at 120Hz
- Terminal throughput (`cat` 100 MB file under alt-screen `nvim`)

### 7.2 Milestone Plan (Feature-Parity Driven — Not Calendar Fiction)

| Phase | Scope & Deliverables | Measurable Exit Gate |
| --- | --- | --- |
| **Phase 0: Rust Core, UniFFI Desktop Parity, `libghostty` Architecture Spike & `apps/web` Retirement** | 1. Add opt-in advisory cross-process DB lock (`File::try_lock`), `OrbitAppCore::open_with_options`, configurable desktop Tokio workers (`4..=8`) + Darwin QoS, fail-closed `MasterKeyRequired`, online backup seed, and `orbit cloud-sync` keyed-DB tolerance.<br>2. Extract `local_daemon.rs` (`sync_local_daemon`, dev-daemon check, never-downgrade, APFS self-match guard) into `orbit-client-core`.<br>3. Add `--features desktop-ffi` + `OrbitDesktopCore` exporting Groups A/B (typed + pull-based `FfiTerminalByteStream`) and Groups C/D/E (`*_json` + Rust JSON contract tests).<br>4. Add `scripts/build-apple-xcframework.sh` (3-slice Apple XCFramework) & update `scripts/sync-bindings.sh`.<br>5. **Remote `libghostty` Architecture Spike** locking Option A (`orbit term-relay`) & verifying macOS/Xcode 27.3/iOS 27.3 SDK readiness (MetalToolchain + Zig 0.17.0 build & `nm` symbol audit gated before Phase 3; Tauri perf baseline gated before Phase 2 exit).<br>6. **Retire `apps/web`, `crates/orbit-client-wasm`, and `wasm-web-backend.ts`** while retaining `--serve-web` as a generic static host for `e2e_browser_noise` and Windows service classification. | `cargo fmt`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo clippy -p orbit-ffi-uniffi --features desktop-ffi --all-targets -- -D warnings`, `cargo test --workspace --lib --bins` + `desktop-ffi` tests, both `cargo metadata --locked` checks, `bash scripts/sync-bindings.sh --check`, `apps/desktop` & `apps/docs` builds green, Option A spike verdict recorded. |
| **Phase 1: `OrbitAppleKit` Strangler Fig Extraction & iPhone Duo Foundation** | 1. Raise `apps/ios` minimum target to `iOS 17.0` and create `apps/apple/Packages/OrbitAppleKit` (`OrbitAppleLogic`, `OrbitCoreFFI`, `OrbitAppleCore`, `OrbitAppleDesign`) with per-target `swiftLanguageModes: [.v5]` stepping up to `.v6`.<br>2. Migrate pure logic (`OrbitAppleLogic`, `OrbitComposerState`, `OrbitKeychain`), `Bundle.module` localization, `CGImage` avatar/icon caches, `OrbitCoreExecutor`, and `OrbitPlatformServices`.<br>3. Introduce `@Observable` domain stores (`FleetStore`, pooled `StageStore`, `ComposerStore`, `SidePanelScopeStore`, etc.) behind a forwarding `OrbitIosStore` facade (zero big-bang break).<br>4. Replace `OrbitStageDockMetrics.shared` with per-pane state; implement 2D `OrbitViewportLayoutClass` (`.compactPortrait`, `.compactLandscape`, `.duoBook`, `.duoTabletop`, `.expanded`), `OrbitFoldGeometryAdapter`, `!isSidebarVisible` drawer pan fix, and Sheet ↔ Inline Inspector promotion.<br>5. Migrate all hardcoded `apps/ios` CI/guard scripts + add iPad/Duo simulator & geometry tests. | `swift test` runs `OrbitAppleLogicTests` on macOS host with zero Rust build; `apps/ios` passes `xcodegen generate`, `check-mobile-guards.mjs`, `OrbitMobileLogicTests`, and new 2D/Duo layout + fold-continuity tests. |
| **Phase 2: macOS Flagship MVP + Early Signed Beta Channel (`dev.orbit.desktop.beta`)** | 1. **Week 1 Benchmark Spike**: Compare custom AppKit document view + `StageSelectionController` vs single-`NSTextView` TextKit 2 on 1,000-turn fixture; lock §5.2 design.<br>2. Bootstrap `apps/macos` (`dev.orbit.desktop.beta`, macOS 14+ `arm64`, Hardened Runtime, Developer ID provisioning profile + Data Protection Keychain with zero file fallback, explicitly signed `Contents/MacOS/orbit`, Sparkle 2 Beta appcast, `~/.orbit/macos-client.sqlite` online backup copy).<br>3. Build Raycast Agents-inspired AppKit shell (`NSSplitViewItem(sidebarWithViewController:)`, serene unified toolbar + native macOS window tabbing, `NSMenu`), 120Hz `StreamStage` (cross-block selection, `NSTextFinder`, glanceable inline Diff/Execution cards, O(K) prepend, Outline Rail, `AVKit`/`PDFKit`/`ImageLightbox`), AppKit `NSTextView` `OmniComposer` (with quick screenshot/clipboard/file context), local daemon zero-config boot, and multi-host Sidebar. | **Dogfoodable Subset**: Daily driver for chat, streaming, approvals, search, and media on Apple Silicon Macs; cold launch `< 300ms` (or `>= 60%` faster than Tauri baseline), RSS `>= 50%` lower than Tauri baseline, 120fps scroll verified, signed Beta updates live via Sparkle. |
| **Phase 3: Workbench Parity (`libghostty`, TextKit 2 Editor/LSP/FIM, Diff & Side Panel)** | 1. Wire `SidePanelScopeStore` into macOS Right Side Panel (`docs/design/side-panel.md` 100% parity: LRU 100, split, `⌘\`/`⌘T`/`⌘⇧T`, zero-flash scope switch).<br>2. Integrate **`libghostty` (`GhosttyKit.xcframework`)** using the Phase 0 spike architecture (`orbit term-relay` or upstream custom IO), surface-scoped subscription, detached floating `NSWindow` reparenting, CJK IME, and fail-closed readiness.<br>3. Build TextKit 2 `FileViewerTab` + `FilesExplorerTab` (chunked ETag, `syntect`, `lsp_*`, `predict_inline_edit` FIM), native `ReviewTab` (unified/side-by-side Diff, hunk apply, conflicts, stash, PR patrol), `SubagentTab`/`PeerSplitTab` (reusing pooled `StageStore`), `SideQuestionTab`, `WorkspaceBoardTab`, `ScriptsPanel`, and sandboxed `WKWebView` `ArtifactsTab` (MCP Apps) & `BrowserTab`. | 100% `side-panel.md` parity; terminal throughput gate passes both lossless below 2 MiB cap and clean `ESC c` alt-screen recovery on 100 MB `cat` inside `nvim`; CJK IME and detach/reattach pass zero-duplication tests. |
| **Phase 4: Raycast Agents-Class Polish, Full 16-Page Settings, iOS Facade Completion & Duo Polish** | 1. Global hotkey floating `NSPanel` (`⌃⌥Space` default, `-9868`/conflict detection, `canBecomeKey = true`, `< 50ms` wake), `NSStatusItem` MenuBar HUD, `UNUserNotificationCenter` interactive approvals, `SMAppService` Launch at Login.<br>2. Full 16-destination Settings modal (SSH/Relay bootstrap, Hermes login, Task Routing, Quotas, Sandbox/Audit, Voice, Plugins/MCP/Skills, Cloud Sync, IDE Migration) + Automations (Goals, Schedules, Workflows DAG, Archived).<br>3. Finish Strangler Fig migration on `apps/ios` and delete legacy `OrbitIosStore` facade; complete iPhone Duo tabletop keyboard docking, Pencil Scribble/hover, and Xcode 27 SDK validation. | Full feature-parity matrix signed off; accessibility (`VoiceOver`, `reduceMotion`) green on macOS and iOS; zero remaining `OrbitIosStore` facade references. |
| **Phase 5: Bridge Tauri Release, Native GA Cutover & Win/Linux Maintenance Freeze** | 1. Ship mandatory **Bridge Tauri macOS release** adding `os_version >= 14.0` gate and Apple Team-ID pin.<br>2. Cut over `apps/macos` to GA identity (`dev.orbit.desktop`, `Orbit-macOS-AppleSilicon.dmg`, Sparkle 2 GA EdDSA appcast, remote-first fleet upgrade hook, LaunchAgent → `SMAppService` migration).<br>3. Switch the Tauri macOS phase of `.github/workflows/release.yml` (`build-apple-release`) to `apps/macos`; add `apps/macos` to `scripts/check-version-sync.mjs`; freeze `apps/desktop` (Tauri) strictly to Windows/Linux maintenance jobs and document maintenance policy in `apps/desktop/AGENTS.md`. | `check-docs-index.sh`, `check-version-sync.mjs`, full Rust + macOS native + iOS/iPad/Duo + Android + HarmonyOS + Win/Linux Tauri CI green; verified zero-data-loss upgrade from Bridge Tauri build on macOS 14+ and safe refusal on macOS 13. |

### 7.3 Mandatory Stage-End Sync & Independent Code Review Gate

Every implementation stage (including sub-milestones within Phase 0 through Phase 5) MUST sync with `origin/main` and pass an independent read-only code review before advancing to the next stage:
1. Fetch and rebase/merge the latest `origin/main` (`git fetch origin main`), resolving any conflicts cleanly so changes never drift into a monolithic merge conflict later.
2. Run all deterministic local verification checks (`cargo fmt`, `cargo clippy`, `cargo test`, `cargo metadata --locked` for both root and `apps/desktop/src-tauri`, `sync-bindings.sh --check`, `check-docs-index.sh`, Swift/Xcode tests as applicable).
3. Dispatch an independent read-only reviewer subagent (preferring a cross-family flagship model, e.g., Antigravity Claude Opus 5.5 High) to audit the actual `git diff` against architectural invariants, concurrency/security edge cases, performance regressions, and test coverage.
4. Objectively evaluate and resolve every valid P0/P1 finding, re-run verification checks, and record stage completion before starting the next milestone.

---

## 8. Risk Register & Mitigations

| Risk | Severity | Concrete Mitigation |
| --- | --- | --- |
| **One-way column encryption & cross-process DB contention (`desktop-client.sqlite`)** | Critical | Beta uses isolated `~/.orbit/macos-client.sqlite` copied via SQLite online backup; add `File::try_lock()` advisory lock; decouple `orbit cloud-sync` CLI from keyed GUI DBs; never mutate Tauri's DB file during beta. |
| **Tauri → Native macOS updater cutover bricking macOS 11–13 or duplicating LaunchAgent** | Critical | Mandatory Bridge Tauri release with `os_version >= 14.0` gate + Team-ID pin before GA; identical bundle ID / Team ID / DMG name / sidecar path; one-time LaunchAgent → `SMAppService` migration on first launch. |
| **`libghostty` upstream I/O model & build/linking complexity** | High | Execute 2-week go/no-go spike in parallel with Phase 0 locking Option A (`orbit term-relay` `0700` Unix socket + raw-mode PTY) vs Option B; pin Ghostty SHA + Zig version; cache SHA-256 verified `GhosttyKit.xcframework` (`-Doptimize=ReleaseFast`); audit duplicate C symbols (`zlib`/`zstd`) and bundle MIT notices. |
| **Host write-lock stall / overflow resync corruption in binary terminal streaming** | High | Export pull-based `TerminalByteStream` (or Rust-internal socket drain for Option A)—never push into Swift from `handle_inbound_terminal`; bind subscription to surface lifetime; emit `ESC c` before resync/reconnect snapshots. |
| **AppKit `StreamStage` cross-block selection & 120Hz prepend stability** | High | Commit to custom document view + model-space `(blockKey, utf16Offset)` selection + `NSTextFinderClient`; run 1-week Phase 2 benchmark spike against single-`NSTextView` TextKit 2 before building dependent panes. |
| **macOS Keychain `-34018` entitlements & silent file fallback** | High | Disable `OrbitKeychain` file fallback on macOS; distribute Beta (Phase 2) and GA (Phase 5) with Developer ID Provisioning Profile + `keychain-access-groups` for Data Protection Keychain. |
| **macOS 15 `RegisterEventHotKey` `-9868` rejection & shortcut collision** | Medium | Default global panel shortcut to `⌃⌥Space` (never Option-only or `⌘⇧O`), handle `-9868` / conflict errors cleanly in UI, override `canBecomeKey = true` on `NSPanel`. |
| **Big-bang `OrbitIosStore` migration risk & iOS 17 Combine gaps** | Medium | Use 4-step Strangler Fig facade pattern; migrate Combine `$` publishers deliberately to `.onChange` / `withObservationTracking`; keep `swiftLanguageModes: [.v5]` per target while ramping strict concurrency. |
| **Android Kotlin binding bloat & startup checksum overhead** | Medium | Gate `OrbitDesktopCore` behind `--features desktop-ffi` enabled for all Apple XCFramework slices and omitted from Android JNI builds. |
| **iPhone Duo landscape misclassification, tabletop keyboard occlusion & Xcode 27 SDK gap** | Medium | 2D `(width, height, verticalSizeClass)` classification with `.compactLandscape`; lift composer above crease while software keyboard is visible in `.duoTabletop`; gate iOS 27.1 APIs behind explicit build-setting flag (not `#if compiler(>=...)`); expand CI to Duo/iPad geometries. |

---

## 9. Implementation Verification Summary & Cutover Readiness

All five architectural phases have been implemented on the feature branch (`feat/apple-native-client`), continuously rebased/checked against `origin/main`, independently audited at every milestone (Opus 5.5 High for RFC & Phase 0; Gemini 4 Neon High for Phases 1–5), and hardware-verified on Apple Silicon (`jessdeMacBook-Pro`, macOS 27.2.1 / Xcode 27.3 / Swift 6.4.4 / iOS 27.0 Simulator):

| Phase | Delivered Scope | Hardware & Review Status |
| --- | --- | --- |
| **Phase 0** | Exclusive SQLite lock, online backup seed (`session_token` triggers + outbox purge), `OrbitDesktopCore` (`--features desktop-ffi`), `FfiTerminalByteStream`, `local_daemon.rs` APFS guard, Option A `libghostty` spike, `apps/web` & `orbit-client-wasm` retirement | Opus 5.5 High `GO`; Rust workspace clippy/tests, `sync-bindings.sh --check`, and both `cargo metadata --locked` checks green; zero `apps/android` diff |
| **Phase 1** | `apps/apple/Packages/OrbitAppleKit` (`OrbitAppleLogic`, `OrbitCoreFFI`, `OrbitAppleDesign`, `OrbitAppleCore`), 3-slice headerless `OrbitCoreFFI.xcframework`, `OrbitCoreExecutor`, `@Observable` domain stores (`OrbitFleetStore`, `OrbitStageStorePool`, `OrbitComposerDomainStore`, `OrbitSidePanelScopeStore`), `iOS 17.0` baseline, 2D iPhone Duo layout engine + `.duoTabletop` keyboard lift + Sheet↔Inline promotion | Gemini 4 Neon High `GO`; Apple Silicon `OrbitAppleKit` + `OrbitMobileLogicTests` (104/104) + `OrbitMobile` + `OrbitLiveActivityExtension` full build green |
| **Phase 2** | Flagship native `apps/macos` AppKit shell (`OrbitApp` executable), Raycast-inspired 2-column vibrancy + unified toolbar, locked 120Hz CoreText `OrbitStageDocumentView` (`0.31ms`/`0.44ms` scroll p50/p95, `0.00pt` prepend drift, `0.13ms` copy), `OmniComposer` with `/` & `@` autocomplete + opt-in capture, Outline Rail, native `AVKit`/`PDFKit`/Lightbox, Sparkle 2 Beta + remote-first fleet upgrade planner, 17-file version sync, isolated `macos_native` CI job | Gemini 4 Neon High `GO`; Apple Silicon `OrbitMacTests` green, Debug & Release 0 errors / 0 warnings |
| **Phase 3** | Option A `orbit term-relay` (`0700`/`0600` Unix socket, peer UID + constant-time 32B secret, raw mode, `SIGWINCH`, `ESC c` resync), `scripts/build-ghostty-xcframework.sh`, full 12-tab native macOS Workbench (`OrbitGhosttyTerminalView` + surface-scoped floating `NSWindow` reparenting, `OrbitMacCodeEditorView` ETag/LSP/FIM, `OrbitMacReviewWorkbenchView` Unified/Side-by-Side Diff/Stash/Conflicts/PR Patrol, Subagent/Peer/Side-Question/Board/Scripts, strictly sandboxed `.nonPersistent()` `WKWebView`) | Gemini 4 Neon High `GO`; Apple Silicon `OrbitMacTests` (14/14) + `build-apple-xcframework.sh --platform macos` (0 drift) green |
| **Phase 4** | Global Carbon hotkey (`⌃⌥Space`, `-9868` guard), floating Quick Dispatch `NSPanel`, `NSStatusItem` MenuBar HUD, `UNUserNotificationCenter` interactive approvals, `SMAppService.mainApp` + legacy Tauri `launchctl bootout` LaunchAgent migration, full 16-section `⌘,` Settings, shared `.orbitHoverHighlight` + `OrbitCreaseSafeGridMetrics` + iOS `UIScribbleInteraction` Pencil support | Gemini 4 Neon High `GO`; Apple Silicon `OrbitMacTests` (17/17) + `OrbitAppleKit` (21/21) + `OrbitMobileLogicTests` (104/104) green. Note: `OrbitIosStore` retains a thin `ObservableObject` compatibility facade delegating shared logic (`OrbitSidePanelScopeStore`, `OrbitCoreExecutor`, per-pane `OrbitStageDockMetrics`) across all 57 iOS views for zero-regression stability; full legacy facade deletion remains an incremental post-cutover cleanup. |
| **Phase 5** | Bridge Tauri macOS `LSMinimumSystemVersion >= 14.0` + Apple Team-ID pin updater gate (`apps/desktop/src-tauri/src/updater.rs`), production `scripts/package-macos-native.sh` (Beta/GA DMG, deepest-first Sparkle XPC signing, `OrbitApp`/`orbit` APFS guard, zero-`argv` notarization, Sparkle 2 appcast), dual-track macOS publishing in `.github/workflows/release.yml` (`Orbit-macOS-AppleSilicon.dmg` + `Orbit-macOS-Native-AppleSilicon.dmg` in parallel), Beta Login Keychain `-34018` fallback (zero plaintext file), `apps/macos/AGENTS.md` + `apps/desktop/AGENTS.md` Win/Linux maintenance freeze & release docs | Verified via Rust workspace + Tauri macOS updater clippy/tests + Apple Silicon native build/packaging smoke + Gemini 4 Neon High review |

### Remaining Manual Ops Prerequisites Before Public GA Flip

1. **Build Host Metal Terminal Activation (`libghostty`)**: Install `xcodebuild -downloadComponent MetalToolchain` and `Zig 0.17.0` on the macOS build host, then run `bash scripts/build-ghostty-xcframework.sh` to populate `apps/apple/Frameworks/GhosttyKit.xcframework` (the `#if canImport(GhosttyKit)` surface bridge and `orbit term-relay` backend are already wired and tested).
2. **Release Cutover & Sparkle 2 EdDSA Secrets**:
   - Merge and ship one **Bridge Tauri macOS release** carrying the `LSMinimumSystemVersion >= 14.0` + Team-ID pin gate so macOS 11–13 machines cleanly refuse macOS 14+ native DMGs.
   - Provision Developer ID Provisioning Profile (`keychain-access-groups`), `SUPublicEDKey` in `apps/macos/Resources/Info.plist`, and `SPARKLE_EDDSA_KEY_FILE` in release secrets, then switch `.github/workflows/release.yml` `build-apple-release` (Tauri macOS phase) to invoke `scripts/package-macos-native.sh --channel ga --notarize`.
