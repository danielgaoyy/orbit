# Orbit Client Architecture & Client Bridge Protocol v2

Desktop, iOS, Android, and HarmonyOS share one pure-Rust presentation model in `crates/orbit-client-core`, paired with SQLite WAL (`orbit-store`) and native transports. (`apps/web` and `crates/orbit-client-wasm` were retired in Phase 0 of [`apple-native-client-rfc.md`](apple-native-client-rfc.md).)

---

## 1. Architectural Principles

1. **Single Authoritative Rust Core (`crates/orbit-client-core` + `crates/orbit-store`)**
   All domain logic, persistence, projection, ranking, and rendering preparation live once in Rust:
   - Multi-host connection pool, `Noise_NKpsk0` encrypted tunnels, SQLite WAL offline replica, and event stream coalescing.
   - Unified sidebar tree (`Needs Attention`, `Pinned`, `Projects`, `Launchpad`), worktree folding, filter/sort/search, and persisted thread `pinned` + `seen_seq` state (`client_thread_prefs`).
   - Incremental conversation stage projection (`AgentStageDelta`, `TurnLiveSegment`, `StepGroup`, `Wakeup`), session plan steps, and full-history prompt outlines.
   - For a provider subagent catchup, the core keeps the first page’s update filter and advances `after_seq` to the highest event sequence in each reply. This also works when every event replaces a cached item or a live event has already arrived ahead of the page. Replies from older daemons omit `page`, so the core uses the previous single-cursor behavior and stops on repeated pages. If a catchup is interrupted before the first reply or between pages, reopening, prewarming or reconnecting starts again from the saved update filter for that host, parent and subagent. Reconnect rebuilds the subscription from that state and discards queued page requests from the interrupted connection. If the inbound channel drops messages, the current connection also resubscribes to provider timelines using those saved filters. Only after the final page can a newer live event advance the restart point. Critical memory eviction resets it to zero.
   - Provider fallback model catalogs, retired-slug migration, effort resolution, unified `CommandKernel` v2 slash command catalogs & submission planning (`query_slash_commands`, `resolve_slash_input`), fuzzy `@` mention ranking, and prompt composition (`/plan`, `/goal`, `/review`, `/compact`, `/btw`, `/loop`, `/monitor`, `/arena`, `/learn`, `/context`, `/doctor`, `\/` verbatim escape).
   - Detached multi-slot VT100 terminal emulation (`terminal_screen_slot` + dirty-row deltas), structured Git diffs (`similar`), bounded 250-line `syntect` highlighting, pure-Rust Mermaid/DOT SVG rendering (`diagram.rs`), and loopback HTTP `206` Range media streaming (`media_server.rs`).
2. **Thin Native Clients**
   Clients own view rendering, platform lifecycle/permissions, native pickers/haptics/keybindings, GPU transitions, and transient UI state only. Never duplicate business logic in TypeScript, Swift, Kotlin, or ArkTS.
3. **Standardized Contract v2 Across Three Bridges**
   - **Desktop (Tauri v2)**: Tauri v2 IPC commands & typed `Channel` streams (`apps/desktop/src-tauri/src/commands/` -> `apps/desktop/src/lib/ipc/`).
   - **Apple (iOS / macOS) & Android**: UniFFI typed records/enums, `MobileCoreListener`, and feature-gated `OrbitDesktopCore` (`crates/orbit-ffi-uniffi` -> `apps/apple/Packages/OrbitAppleKit/Sources/{OrbitCoreFFI,orbit_ffi_uniffiFFI/include}` & `apps/android/.../uniffi/orbit_ffi_uniffi/`).
   - **HarmonyOS**: `ohos-rs` N-API JSON DTOs & `subscribeEvents` (`crates/orbit-ffi-ohos/src/{facade,napi}/` -> `apps/harmony/entry/src/main/cpp/types/liborbit_ohos/index.d.ts`).

---

## 2. End-to-End Reactive Dataflow

```mermaid
flowchart TD
  Hosts["Local & Remote Orbit Daemons"] -->|"Noise_NKpsk0 · Direct / Relay / Peer-Bridge"| Core["orbit-client-core (OrbitClientCore)"]
  Core <-->|"Replica, Host Profiles, Projects, client_thread_prefs"| Store["orbit-store (SQLite WAL)"]
  Core -->|"Coalesced CoreNotification"| Tauri["Tauri IPC + Channel (Desktop)"]
  Core -->|"MobileCoreListener"| UniFFI["orbit-ffi-uniffi (iOS / Android)"]
  Core -->|"OhosCoreNotification JSON"| NAPI["orbit-ffi-ohos (HarmonyOS N-API)"]

  Tauri -->|"Delta Pull & Snapshot"| DesktopUI["Desktop React / Zustand Store"]
  UniFFI -->|"Delta Pull & Snapshot"| AppleUI["iOS SwiftUI Store"]
  UniFFI -->|"Delta Pull & Snapshot"| AndroidUI["Android Compose ViewModel"]
  NAPI -->|"Delta Pull & Snapshot"| HarmonyUI["HarmonyOS ArkUI V2 Store"]
```

### Pull-on-Notify Delta Flow

Bridges emit lightweight invalidations (`CoreNotification`) carrying only identifiers (`host_id`, `agent_id`, `cwd`, `slot`) rather than serializing full snapshots on every streamed token:

1. Daemons stream wire events into `OrbitClientCore`.
2. `OrbitClientCore` coalesces high-frequency streams and updates SQLite-backed projections via an async batched `ReplicaWriter`.
3. Platform bridges emit typed notifications (`stage_updated`, `fleet_updated`, `host_updated`, `git_updated`, `files_updated`, `terminal_updated`, `composer_draft_changed`, `ui_preferences_changed`).
4. Client stores pull incremental deltas (`agent_stage_delta`, `fleet_sidebar_request`, `git_review`, `terminal_screen_delta_slot`) keyed by `revision`.

### Key Projection Contracts

- **Mid-turn steering**. A `Dispatched` or `Settled` delivery update binds a human steer to the running `delivery_turn_id` for display. Each prompt retains its own message key and outline anchor. New items for that turn appear under the latest matching prompt, while earlier items keep their positions. Live deltas and history replay use the same rule. Prompts without evidence of delivery, including those from older daemons, retain their original turn association.
- **Deterministic Recency Ordering**: Default `Recent` ordering (sidebar unclassified threads, curated workspaces, top peer strip) sorts strictly by monotonic `last_human_prompt_at_rfc3339` descending with immutable `created_at_rfc3339` fallback and `agent_id` tie-break—assistant replies, streaming finalizations, worker callbacks, auto-naming, and board edits never reorder threads. `Needs Attention` continues to sort by `updated_at_rfc3339`.
- **Session Plan Projection (`SessionInsightsView.plan_steps`)**: Ordered list of `{ id, title, status, active_form?, updated_seq }` (`pending`, `in_progress`, `completed`, `skipped`, `failed`) replayed from plan tool snapshots and ACP checklists. Reused across `aux_unchanged` deltas; malformed/failed tool calls preserve the prior plan.
- **Full-History Outline Anchors (`outline_prompts`)**: Projects every non-compaction user prompt `(seq, preview)` across the entire session from SQLite's `(agent_id, seq)` index without loading off-page payloads. Desktop's `ChatOutlineRail` renders up to 17 ticks before folding and auto-paginates on jump.
- **O(K) Upward History Pagination**: `CachedTimeline::prepend_older` and `stage_cache.rs` merge older history batches in O(K) by reusing unchanged suffix `Arc<StageTurnView>` slices with exact absolute `turn_index`. Historical code blocks cap `syntect` highlighting at 40 lines (`HISTORICAL_MARKDOWN_CODE_HIGHLIGHT_LINES`).
- **Zero-Base64 Binary Multimodal Streaming (`RichBlockView::Media`)**: `resolve_media_url` (`MediaUrlView`) returns authenticated loopback HTTP/1.1 Keep-Alive + `206 Partial Content` URLs served by `media_server/`, supporting query-param remote variants (`?preview=1&w=&q=`, `?poster=1&w=`, `?stream=preview`, `?download=1`) backed by server-side previews, a lazy 2-lane Relay E2EE media pool, and persistent chunk disk caching across Desktop, iOS (`AVPlayer` / `PDFKit`), Android (`VideoView` / `PdfRenderer`), and HarmonyOS (native ArkUI `Image` / `Video`) with zero FFI ABI changes.
- **Conversation-Dimension Personal Agent Briefing (`personal_agent_briefing`)**: Projects fleet state strictly at the `Conversation` + `PersonalRouter` dimension across all native clients—excluding internal `SessionTier::Subagent` sessions from `needs_you`, `missions[*].workers`, `other_active`, `waiting`, and counts while rolling active internal subagent work up into the owning Conversation's `Running` state and clearing `BriefingDecisionKind::Error` once acknowledged via `mark_agent_read`.

---

## 3. Client Bridge Protocol v2 Surface

Canonical DTOs live in `crates/orbit-client-core/src/contract.rs` (plus `sidebar.rs`, `stage/`, `composer.rs`, `catalog.rs`, `diagram.rs`, `render/`):

| Capability | Rust Core (`orbit-client-core`) | Desktop Tauri (`src-tauri`) | UniFFI (`orbit-ffi-uniffi`) | HarmonyOS N-API (`orbit-ffi-ohos`) |
| --- | --- | --- | --- | --- |
| Bridge info & FTS5 search | `BridgeInfoView`, `search_messages{,_remote}` | `get_bridge_info`, `search_messages{,_remote}` | `bridge_info`, `search_messages{,_remote}` | `bridgeInfoJson`, `searchMessages{,Remote}Json` |
| Sidebar tree & prefs | `fleet_sidebar` (`FleetSidebarRequest`) | `get_fleet_sidebar` | `fleet_sidebar_request` / `fleet_sidebar` | `fleetSidebarByRequestJson{Async,}` |
| Incremental stage & history | `agent_stage_delta`, `agent_stage_prepend_delta`, `provider_subagent_turns`, `get_tool_call_diff`, `open_agent_timeline` / prewarm | `get_agent_stage{,_delta,_prepend_delta}`, `get_tool_call_diff`, `get_provider_subagent_turns` | `agent_stage_delta_request`, `agent_stage_prepend_delta`, `agent_stage_turns_slice`, `provider_subagent_turns` | `agentStageDeltaByRequestJsonAsync`, `agentStagePrependDeltaJson`, `agentStageTurnsSliceJsonAsync`, `openAgentTimelineAsync`, `prewarm*`, `providerSubagentTurnsJson` |
| Delivery, stall & control ops | `interrupt_agent_and_continue`, `get_control_operation_status`, `update_agent` | `interrupt_agent_and_continue`, `update_agent` | `interrupt_agent_and_continue`, `get_control_operation_status`, `update_agent` | `interruptAgentAndContinue`, `getControlOperationStatusJson`, `updateAgentJson` |
| Thread prefs & dual-path UI prefs | `mark_agent_{seen,read,unread}`, `toggle_pin_agent`, `reorder_pinned_agents`, `seed_thread_prefs`, `{,update_}ui_preferences` | 1:1 Tauri IPC | 1:1 UniFFI | `markAgent{Seen,Read,Unread}`, `togglePinAgent`, `reorderPinnedAgentsJson`, `seedThreadPrefsJson`, `{get,update}UiPreferencesJson` |
| Composer, models & live drafts | `fallback_provider_catalogs`, `resolve_model_selection`, `slash_commands`, `query_slash_commands`, `resolve_slash_input`, `rank_mention_candidates`, `compose_prompt`, `{get,set,delete}_composer_draft`, `sync_composer_draft` | 1:1 Tauri IPC | 1:1 UniFFI + `send_prompt_with_behavior` | `fallbackProviderCatalogsJson`, `resolveModelSelectionJson`, `slashCommandsJson`, `querySlashCommandsJson`, `resolveSlashInputJson`, `rankMentionCandidatesJson`, `composePromptJson`, `*ComposerDraft*` |
| Warm `/btw` side sessions | `build_side_question_context`, `ask_side_question`, `warm_side_session`, `cancel_side_question`, `{get,reset}_side_question_thread`, `promote_side_question_to_session` | 1:1 Tauri IPC | `FfiSideQuestionEvent::Rich` + typed/JSON methods | `askSideQuestion`, `warmSideSessionJson`, `cancelSideQuestion`, `{get,reset}SideQuestionThread*`, `promoteSideQuestionToSessionJson` |
| Goals, rewind & schedules | `{start,update,control}_goal_run_on_host`, `{preview_,}rewind_agent`, `fetch_schedule_runs_confirmed` | 1:1 Tauri IPC | `start_goal`, `{update,control}_goal_run`, `{preview_,}rewind_agent`, `update_schedule`, `fetch_schedule_runs_confirmed` | `{start,update,control}GoalRunJson`, `{preview,}RewindAgentJson`, `updateScheduleJson`, `fetchScheduleRuns` |
| Files, highlighting & media | `read_workspace_file` (chunked ETag), `highlight_workspace_code_capped_with_plain_lines`, `resolve_media_url`, `download_media_to_local_path_async`, `detect_diagram_kind`, `render_diagram` | `read_workspace_file`, `resolve_media_url`, `save_media_file`, `save_local_file`, `save_exported_transcript`, `render_diagram` | `read_workspace_file_request`, `highlight_workspace_code`, `resolve_media_url`, `detect_diagram_kind`, `render_diagram` (+ `save_*` via `desktop-ffi`) | `readWorkspaceFile{Request,}Json`, `highlightWorkspaceCodeJson`, `resolveMediaUrlJson`, `detectDiagramKind`, `renderDiagramJson` |
| Git, Board CAS, Workspaces & Dev Scripts | `git_{push,discard_files}_on_host`, `git_review_for_mode`, `update_workspace_board_cas_on_host`, `resolve_workspace_conflict`, `create_workspace_v2`, `{archive,unarchive,rename}_workspace_confirmed`, `{list,start,stop}_workspace_script*` | 1:1 Tauri IPC | Confirmed UniFFI RPCs (`git_*`, `update_workspace_board_cas`, `resolve_workspace_conflict`, workspace & scripts) | `gitPushJson`, `gitDiscardFilesJson`, `gitReviewJson`, `updateWorkspaceBoardCasJson`, `resolveWorkspaceConflict`, `*Workspace*`, `*WorkspaceScript*` |
| Multi-slot terminal deltas & detached handoff | `terminal_screen_delta_slot`, `start_terminal_slot`, `ensure_terminal_attached_checked`, `write_terminal_input_checked`, `subscribe_terminal_binary` | 1:1 Tauri IPC + `subscribe_terminal_binary`, `open_detached_terminal_window`, `reattach_detached_terminal`, `ack_terminal_reattach` | 1:1 UniFFI + `FfiTerminalByteStream` (`desktop-ffi`) | `terminalScreenDeltaSlotJson`, `startTerminalSlot` |
| Personal Agent & routing | `discover_fleet_router_hosts`, `{get,set}_primary_router_selection`, `set_account_default_mode`, `personal_agent_briefing`, `list_personal_agent_activity` | 1:1 Tauri IPC | 1:1 UniFFI | `discoverFleetRouterHostsJson`, `getRouterConfigJson`, `{get,set}PrimaryRouterSelectionJson`, `setAccountDefaultMode`, `personalAgentBriefingJson`, `listPersonalAgentActivityJson` |
| Task routing, CLI harness updates & multi-account failover | `{get,update}_task_routing_policy`, `resolve_task_route`, `refresh_recommended_task_routing`, `{list,update}_cli_harnesses`, `refresh_provider_models_now`, `{list,create,delete,set_default,rename}_account_slot*`, `set_account_failover_policy`, `{switch,reconcile}_conversation_*`, `{start,submit,cancel}_account_slot_login` | 1:1 Tauri IPC | 16 routing, harness update & account failover RPCs | 16 N-API exports in `napi/routing_accounts.rs` |
| Security, memory, plugins & usage | `{get,update}_sandbox_config`, `get_audit_chain_status`, `export_{audit_chain,diagnostic_bundle}`, `compact_agent_context`, `{inspect,execute}_external_ide_migration`, `*project_memor*`, `*plugin*`, `export_host_pairing_uri`, `get_usage_insights`, `{list,toggle}_external_mcp_server*`, `list_managed_skills` | 1:1 Tauri IPC | Mobile subset + full CRUD via `OrbitDesktopCore` (`desktop-ffi`) | Matching N-API exports in `napi/pr6_settings.rs` |
| Voice, FIM, PR Patrol & MCP Apps | `*_voice_*`, `{get,update}_fim_config`, `predict_inline_edit`, `run_pr_patrol`, `read_mcp_resource_async`, `call_artifact_mcp_tool_async` | 1:1 Tauri IPC | Full parity via `OrbitDesktopCore` (`desktop-ffi`); mobile subset planned | Planned for mobile FFI |

---

## 4. Cross-Client Parity & Shared Domain Primitives

- Hermes reuses the existing host-scoped account RPCs (`ListAccountSlots`, `SetDefaultAccountSlot`, `DeleteAccountSlot`, `{Start,Submit,Cancel}AccountSlotLogin`) with `provider=acp` and virtual `slot_id` keys: `hermes:<pool>` for guided login (`env_dir` OAuth or `api_key` one-time masked input) and `hermes:<pool>:<cred_id>` for listing, priority switching (`hermes auth priority <pool> <id> 0`), and removing pooled credentials (`hermes auth remove`). Dynamically discovered login methods travel via the optional backward-compatible `ProviderMultiAccountCapability.login_methods` (`Vec<ProviderLoginMethodOption>`) on `AccountSlotsSnapshot`, keeping zero Orbit-managed isolated slot directories and zero breaking FFI changes. For remote hosts (`!is_local`), `orbit-client-core` forces `remote_mode = true` and synchronously binds a short-lived local loopback callback relay (`login_loopback.rs`) before notifying the UI so loopback PKCE redirects (`127.0.0.1` / `localhost`, Hermes & Claude Code) forward seamlessly over Noise E2EE via `SubmitAccountSlotLoginCode` instead of hitting browser `ERR_CONNECTION_REFUSED`, falling back cleanly to localized manual URL paste on port collision. Desktop requests `ListAcpAgents` and receives `AcpAgentsSnapshot` for catalog changes on that host.

- **Unified Core Projections (`stage/`, `subagents.rs`, `composer.rs`, `personal_agent.rs`, `usage.rs`)**:
  - `orbit-client-core` precomputes `RichBlockView.content_hash`, `StageTurnView.{fold_hint, display_segments, has_visible_body, fork_up_to_seq, footer_reply_text, effective_work_duration_ms, trailing_activity_started_at_ms}`, `AgentCardView.{activity_state, foreground_phase, waiting_on, foreground_started_at_ms, is_foreground_running, is_background_waiting, supports_fast_mode}`, hidden wakeup filtering, stall thresholds (`30 s` soft / `90 s` hard / `10 s` streaming tail silence), `GOAL_SUCCEEDED_AUTO_DISMISS_MS = 4000`, `ContextOccupancyLevel`, and deterministic 24-animal subagent portraits (`avatar_slug`).
- **Unified `CommandKernel` v2 & `ComposerStatusShelf` (`composer/command_kernel.rs`)**:
  - All five native clients (Desktop, macOS, iOS, Android, HarmonyOS) share one Rust slash-command catalog and submission planner (`query_slash_commands` + `resolve_slash_input`), merging five command sources in deterministic precedence (`Built-in > Custom Command > Skill > MCP Prompt > Provider Runtime`) with explicit namespace escape hatches (`/cmd:<name>`, `/skill:<name>`, `/mcp:<server>:<prompt>`, `/provider:<name>`), provider duplicate suppression, and `OrbitAppCore` auto-hydration of external MCP prompts and runtime provider slash commands (`orbit.provider_slash_commands`).
  - `resolve_slash_input` emits a typed `ResolvedSlashPlanView` covering zero-config `/goal <objective>` (`StartGoalAndPrompt` / `CreateAgent.goal_spec`), real `SessionMode::Plan` enforcement for `/plan` & `/grill-me` (`force_queue_if_busy_non_plan` + pre-plan mode restoration), `/review` scope parsing (`Uncommitted` / `Staged` / `Branch` / `Commit`), sub-minute `@every <secs>s` `/loop` heartbeats and `/monitor` conditional timers, `/compact [focus] --then <follow_up>`, `/rewind [steps]`, `/model`, `/effort`, `/fast`, `/btw`, `/fork [--worktree]`, `/arena`, `/learn`, `/context`, `/doctor`, and capability-gated `SlashCommandInvocation` payloads expanded server-side on `HostInfo.supports_command_kernel_v2` daemons (preserving `<ATTACHED_CONTEXT>` attachments, quotes, and stacked skills, with client-side fallback for older daemons).
  - All five clients consolidate active session automations (`GoalRunRecord`, session-scoped `Heartbeat` loops, and armed `ConditionalTimer` monitors) into a unified single-row `ComposerStatusShelf` above the composer input with pause/resume/stop controls.
- **Live Cross-Device Composer Drafts**: `WireMessage::{SyncComposerDraft, ListComposerDrafts, ComposerDraftUpdated, ComposerDraftsSnapshot}` (capped at `64 KiB`, sentinel scope `"__draft__"`) run through daemon's lock-minimal ephemeral `LiveComposerDraftStore` (512-scope LRU, zero SQLite I/O on keystrokes, zero self-echo) and client `ComposerDraftCoalescer` (80 ms normal / 250 ms paste / 0 ms clear or config change), emitting `CoreNotification::ComposerDraftChanged` only.
- **Unified Mobile Multi-Host UX (iOS / Android / HarmonyOS)**:
  - All three mobile clients display all paired hosts in `orbit-client-core`'s exact order (deduplicating Pinned by `(host_id, agent_id)`, carrying explicit `host_id` on every action, and combining `[Settings]` + conditional Fleet Health Pill + `[Archived]` in the footer).
  - External web links route through a vendor-agnostic two-step pipeline: block unsafe schemes (`javascript:`, `data:`, `file:`, etc.), probe OS native app ownership for public HTTP(S) URLs (Android API 30+ `FLAG_ACTIVITY_REQUIRE_NON_BROWSER`, iOS `universalLinksOnly: true`, HarmonyOS `appLinkingOnly: true`), and fall back to a persistent-cookie in-app browser (Chrome Custom Tabs, topmost-VC `SFSafariViewController`, or dedicated `OrbitExternalBrowserOverlay`) without dismissing underlying sheets (OAuth stays on the system browser).
  - Managed and provider-native subagents reuse each platform's canonical main-Stage row renderer with strict `(host_id, agent_id, cwd)` isolation.
  - Conversation Header v2 maintains a strict `1 Left + 1 Title + <= 2 Right` chrome (`[Overview + dot]` + `[•••]` with zero context-occupancy badge on `•••`), moving on-demand Context Occupancy into the `•••` menu.

---

## 5. Persistence, Outbox & Scoped Tool Contracts

- **Thread Preferences & Drafts (`orbit-store`)**: `client_thread_prefs` (`seen_seq`, `is_pinned`, `pinned_order`, `updated_at_ms`) and `composer_drafts` persist in SQLite WAL with cascade cleanup and atomic `opt_* -> ag_*` optimistic-ID reconciliation. Legacy UI storage migrates once via `seed_thread_prefs`.
- **Durable Mobile Outbox & Master Key Encryption**: `client_pending_outbox` stores durable host-scoped FIFO wire commands (capped at 100 entries) with at-least-once delivery across crashes. Mobile clients open keyed databases via `OrbitMobileCore.newWithMasterKey` / `OrbitHarmonyCore.newWithMasterKey` (32-byte platform-protected key); see [`cloud-sync.md`](cloud-sync.md).
- **Scoped Git Review Consistency**: `orbit-client-core` tracks per-slot `(canonical_cwd, Option<path>, staged)` request epochs, physical `(repo_root, repo_prefix)` directory identity (`cwd_identity_epoch`), and worktree mutation watermarks (`status_reverify_pending`, `diff_revision`, `status_revision`, `diff_in_flight`, `last_diff_error_revision`). Paths use `--literal-pathspecs`, `-z` NUL separation, and non-blank validation (never `.trim()` on non-blank POSIX paths) to preserve trailing spaces and special characters end-to-end.
- **Bounded File Highlighting & Chunked Reads**: `highlight_code_lines_prefix_bounded_with_plain_lines` enforces 250 lines, 1 KiB regex line budget, 4 KiB preview cap, and 64 KiB total `syntect` budget. Multi-megabyte files use ETag-verified continuation chunks (`readWorkspaceFileRequest`); binary tails or mismatches lock read-only permanently.
- **Multi-Slot Terminal Deltas, Native Streaming & Acknowledged Detached Handoff**:
  - `TerminalGridEmulator::snapshot_with_delta_for_slot` uses cross-chunk `AnsiClearScanner` (checking only the first ED parameter so `CSI 0;2 J` never false-clears) and a monotonic `(request_id, bind_gen)` pending-bind barrier preventing input leakage across shell replacements.
  - All terminal slot allocations (both interactive attachment and reconnect) share `allocate_free_terminal_slot` (excluding occupied, pending-create, pending-attach, blocked, and suppressed slots with no fallback to slot `1`).
  - **Acknowledged Detached Reattachment (`reattach_detached_terminal` / `ack_terminal_reattach`)**: Reattaching a floating terminal window allocates/verifies the native slot, mints a unique `request_id`, registers a bounded `5 s` oneshot waiter in `DesktopAppState::pending_terminal_reattach_acks` (guarded by RAII cleanup), verifies `"main"` exists, and emits `orbit://reattach-terminal` strictly via targeted `app.emit_to("main", ...)`. The main window awaits host/epoch-validated tab commitment and always replies with `ack_terminal_reattach(request_id, ok, error)` (which rejects callers whose `window.label() != "main"`). Only after `ok == true` does Rust focus `"main"` and close the detached window (propagating close failures); subscription cleanup is deferred to `WindowEvent::Destroyed` so rejected, timed-out, or failed closes preserve the detached window and its live PTY stream.
  - **Fail-Closed Native Binary Stream & Command Readiness (`subscribe_terminal_binary`)**: Because Tauri disables raw terminal bytes on `subscribe_core_events` (`include_terminal_raw_bytes = false`), `XtermPane` restricts legacy slot fallback strictly to non-Tauri browser runtimes. When `subscribe_terminal_binary` fails in Tauri (embedded or detached), the pane surfaces a localized error with an in-place **Retry connection** action, blocks keyboard input, unregisters paste targets, and blocks programmatic Markdown command delivery (`checkTerminalStreamReady`, checked both before queuing and immediately before queued execution) until binary subscription succeeds.
- **Capability-Negotiated Board CAS**: Clients check `HostInfo.board_cas_supported` and reject guarded writes (`Some(revision)`) locally against older daemons while still permitting explicit Force Overwrite (`None`).

---

## 6. HarmonyOS N-API Bridge (`crates/orbit-ffi-ohos`)

- **Structure**: `facade/*` holds host-testable Rust logic (zero `napi_ohos` imports); `napi/*` binds exports to `OrbitHarmonyCore`; every `.rs` file stays `<= 600` lines.
- **Contract surface**: Currently exposes **364** N-API methods verified by `bash scripts/check-ohos-dts-sync.sh --print-count`, and **29** Rust DTO fixtures verified against **28** ArkTS interfaces by `export_dto_fixtures --check` + `node scripts/check-harmony-dto-contract.mjs`.
- HarmonyOS uses `createScheduleConfirmedJson` to await the daemon's schedule or validation error before clearing the form. The existing `createScheduleJson` method still queues the request. For command monitors, the HarmonyOS form sets `parse_command_line` to split its single text field into a program and arguments. Structured callers can continue passing arguments directly.
- Notification edits read the host's current preferences with `listPushDevicesJson` and send the full `preferences` object with `keep_existing_gateway_token` enabled. Only the seven user-facing switches are cached locally after confirmation.
- **Async worker pool & caching**: Large snapshots (`fleetOverviewJsonAsync`, `hostDetailJsonAsync`, `fleetSidebarByRequestJsonAsync`, `agentStageDeltaByRequestJsonAsync`, `agentStageTurnsSliceJsonAsync`, `openAgentTimelineAsync`, `prewarm*`) run on the N-API worker pool. Memory mutations (`confirmProjectMemoryJson` / `deleteProjectMemoryJson`) accept an optional authoritative `cwd` and maintain strictly bounded 2048-entry LRU/ambiguity tables in `facade/memory_cwd_cache.rs` (failing closed on ambiguous multi-workspace collisions).
- **Perf hooks**: Building with `--features perf-hooks` enables `debugReplayStageDeltasJson(hostId, agentId, framesJson)` (up to 8 MiB / 5000 frames at 40 fps); standard builds return `perf hooks disabled`.

---

## 7. Apple Desktop UniFFI Extension (`desktop-ffi`), Exclusive Storage Lock & Sidecar Sync

- **Feature-Gated UniFFI ABI (`crates/orbit-ffi-uniffi` `--features desktop-ffi`)**: Apple XCFramework slices (`macos-arm64`, `ios-arm64`, `ios-arm64-sim` built by `scripts/build-apple-xcframework.sh`) enable `desktop-ffi` for one unified Swift binding (`OrbitMobileCore.openDesktop` + `OrbitMobileCore.desktopBridge() -> OrbitDesktopCore` + `FfiTerminalByteStream`), while Android JNI stays on default features with zero Kotlin bloat. Inside Noise, wire discriminators remain `0x00` (compressed JSON), `0x01` (terminal frames), `0x02` (uncompressed JSON), and `0x03` (binary media Range frames).
- **Exclusive DB Lock & Safe First-Launch Seed (`crates/orbit-store/src/bootstrap.rs`)**: `OrbitStore::open_with_options` and `OrbitAppCore::open_with_options` support opt-in advisory exclusive file locking when `require_exclusive_lock` is enabled (`<db>.lock` via `std::fs::File::try_lock()` held for the entire `OrbitStore` lifetime), fail closed with `StoreError::MasterKeyRequired` before any WAL/DDL mutation when opening a keyed DB without a key, support configurable desktop Tokio worker threads (`4..=8`) with Darwin QoS initialization (`pthread_set_qos_class_self_np`), and seed a fresh native DB (`macos-client.sqlite`) from a legacy unkeyed `desktop-client.sqlite` via single-step SQLite online backup (`backup.step(-1)`), clearing `client_pending_outbox` in the copy and publishing atomically without touching the source DB.
- **Pull-Based Raw Terminal Byte Stream (`FfiTerminalByteStream`)**: Subscribes directly to `orbit-client-core`'s bounded raw terminal channel (`try_recv_chunk` fast path + bounded `next_chunk` via `block_on_shallow`, lock-free `close()`), surfacing `is_resync` on overflow or reconnect snapshots without spawning per-chunk OS threads or copying bytes through `CoreNotification`.
- **Shared Local Sidecar Sync (`crates/orbit-client-core/src/local_daemon.rs`)**: Pure-Rust bundled CLI install and never-downgrade local daemon reconciliation (respecting dev LaunchAgents and checking `(dev, ino)` to avoid case-insensitive APFS `Orbit`/`orbit` self-matches), shared without any Tauri dependency. See [`apple-native-client-rfc.md`](apple-native-client-rfc.md) for the full Apple Native rollout roadmap.

---

## 8. Host-Scoped Voice, FIM & PR Patrol

- **Voice RPCs**: All voice entry points take explicit `host_id` and correlate by UUID (`get/update_voice_config`, `download/delete_voice_model`, `transcribe_voice_audio`, `parse_voice_transcript`, `approve_voice_permission`, `synthesize_voice_speech`). `system_client_fallback` delegates capture to native/Web Speech; `voice_client_tts_required` delegates synthesis to client TTS; `requires_visual_confirmation` always routes plan, `human_only`, unassessed, or High/Critical requests to visual approval UI.
- **FIM & Orbit Patrol**: `get_fim_config`, `update_fim_config`, `predict_inline_edit` (`InlineEditInput`), and `run_pr_patrol` take explicit `host_id` and return correlated daemon replies (see [`daemon-and-shim.md`](daemon-and-shim.md)).
- **Zero-Click Local Bootstrap, Self-Healing & Live Capabilities**:
  - Desktop (`apps/desktop`) and native macOS (`apps/macos`) call `OrbitAppCore::ensure_local_daemon_ready_async(force_retry)` non-blockingly at startup, exposing `FleetOverviewView.local_bootstrap` (`LocalBootstrapStatusView`: `stage`, `error`, `opted_out`). `local_daemon::ensure_local_daemon_running` stages any newer bundled sidecar atomically to `~/.local/bin/orbit` first (never launching from read-only `.dmg` mounts or downgrading newer binaries), attaches with 0 ms restart via loopback `/healthz` when already healthy, and honors `KV_LOCAL_HOST_OPT_OUT` whenever a user explicitly removes the local host (`remove_host`).
  - `transport.rs` self-heals local host reconnect failures on 401 secret rotation, port shifts (`daemon.addr`), or crashed local daemons (bounded cooldown).
  - `HostMemoryState` starts with empty `available_providers` (no fabricated CLIs), adopts empty `Welcome.available_providers` truthfully, requests `RefreshHostCapabilities` on connect and draft creation, and exposes `HostDetailView.{provider_readiness, cli_install_jobs}` plus `refresh_host_capabilities`, `install_cli_harness`, `cancel_cli_harness_install`, and `uninstall_cli_harness` across Tauri IPC, UniFFI, and OHOS N-API.

---

## 9. Modular Client Core & Binding Verification Workflow

- **Modular Client Core & Binding Optimizations**:
  - `orbit-client-core` is modularized under `src/{app_core/,stage/,render/}` with unified `PendingRpcTable` + `NativeWireRpcMux` (isolating PTY binary frames), batched `ReplicaWriter`, revision-keyed `SidebarViewCache`, true-LRU diff/highlight caches, and `enforce_memory_cache_bounds`. Gating `app_core`, `media_server`, `TermRelayHandle`, `TerminalGridEmulator` (`vt100`), and `syntect` behind the default `app-core` Cargo feature excludes client rendering engines from the production `orbit` CLI binary while keeping full feature coverage across all native client bridges and WASM.
  - `AgentStageDeltaView.tail_segment_patch` (`StageTailSegmentPatchView` driven by `known_tail_*` baseline hints on `AgentStageDeltaRequest`), process-global monotonic `StageTurnView.turn_revision`, packed `0x01RRGGBB` `FfiHighlightedToken.{fg_rgb,light_fg_rgb}`, persistent `2 MiB`-stack Apple `OrbitCoreExecutor` workers, and immutable Kotlin UniFFI `val` records (`apps/android/uniffi.toml` + `compose_compiler_config.conf`) eliminate per-token full-turn FFI clones, hex-color string parsing, per-RPC thread spawns, and unnecessary Compose recompositions.
- `apps/desktop` code-splits Settings, Automations, Command Palette, modals, Side Panel tabs, `xterm.css`, and non-English locales (`zh-CN`/`ja`), modularizes IPC under `src/lib/ipc/{types,helpers,client}.ts`, and guards 100% Tauri handler parity via `node scripts/check-desktop-guards.mjs`.

```bash
# 1. Regenerate & verify iOS (Swift), Android (Kotlin), and HarmonyOS (.d.ts + DTOs)
bash scripts/sync-bindings.sh
bash scripts/sync-bindings.sh --check
bash scripts/check-ohos-dts-sync.sh --print-count
cargo run -p orbit-ffi-ohos --bin export_dto_fixtures -- --check
node scripts/check-harmony-dto-contract.mjs

# 2. Rust workspace checks
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo clippy -p orbit-ffi-uniffi --features desktop-ffi --all-targets -- -D warnings
TMPDIR=/tmp cargo test --workspace -- --test-threads=4
TMPDIR=/tmp cargo test -p orbit-ffi-uniffi --features desktop-ffi -- --test-threads=4

# 3. Desktop backend + frontend checks
cargo clippy --manifest-path apps/desktop/src-tauri/Cargo.toml --all-targets -- -D warnings
(cd apps/desktop && npx tsc -p tsconfig.app.json --noEmit && npm test && npm run build)

# 4. Apple shared SwiftPM unit tests (fresh-clone safe) & iOS Swift parse verification
swift test --package-path apps/apple/Packages/OrbitAppleKit
```
