# Changelog

All notable changes to Orbit are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and Orbit adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Prebuilt binaries and `SHA256SUMS.txt` manifests for every tag live on [GitHub Releases](https://github.com/danielgaoyy/orbit/releases).

---

## [Unreleased]

---

## [0.17.4] - 2027-01-02

### Added
- **In-Orbit Session Runtime Restart (`/restart`) & Host Terminal Recovery (`orbit-protocol`, `orbit-daemon`, `orbit-client-core`, `orbit-ffi-uniffi`, `orbit-ffi-ohos`, `apps/desktop`, `apps/macos`)**: added `RestartAgentRuntime` and `/restart` to cleanly recycle wedged CLI/ACP shims (such as stalled Hermes sessions) while preserving transcript history and `persistence_ref`, plus quick **Restart Session Runtime** and **Open Host Terminal** actions in macOS toolbar `···`, Personal Agent Briefing Rail, Live Stall banner, and Desktop topbar `···` ([#398](https://github.com/danielgaoyy/orbit/pull/398)).
- **macOS Native Composer Telemetry Bar (TTFT, tok/s, Tokens, Cache, Cost) & Display Toggles (`apps/apple`, `apps/macos`)**: mounted an off-main-thread native telemetry bar backed by strongly-typed `FfiSessionTelemetrySnapshot` beneath both Main Stage and Subagent/Peer composers (enabled by default), with click-to-toggle **Session Stats** and **Token Usage** popovers, inline quick-customize toggles, and trilingual **Settings → Appearance → Composer Stats Bar** controls (`settings.composerFooter`) ([#398](https://github.com/danielgaoyy/orbit/pull/398)).

### Fixed
- **Hermes ACP Hang After Idle Background Updates (`orbit-store`, `orbit-providers`, `orbit-daemon`)**: prevented unsolicited post-settlement `session/update` frames (`streaming: true`, e.g., background connector auth timeouts) from resurrecting already-ended turns on daemon reattach, auto-finalized idle unsolicited message chunks after 1500ms, and recycled wedged ACP shims on 10s `session/cancel` timeout instead of deferring subsequent user prompts indefinitely ([#398](https://github.com/danielgaoyy/orbit/pull/398)).
- **Duplicate "Signed Out" Quota Cards on macOS Settings (`apps/macos`)**: aligned Settings → Live Provider Quotas with Desktop and iOS by deduplicating per `(provider, slot)`, hiding `.unauthenticated` / `.unsupportedAuth` default profiles alongside signed-in account slots, and mapping probe errors to calm localized summaries without exposing local filesystem paths ([#398](https://github.com/danielgaoyy/orbit/pull/398)).
- **macOS Sidebar Curated Workspace Auto-Expand Regression (`apps/macos`)**: stopped `revealSessionInSidebar` from forcibly expanding curated workspaces whenever selected or on UI preference refreshes, restoring Tauri Desktop parity where clicking a curated workspace activates its primary session as a compact highlighted row and tree expansion is strictly explicit via `···` / context menu ([#398](https://github.com/danielgaoyy/orbit/pull/398)).

---

## [0.17.3] - 2026-12-30

### Changed
- **Wave-3 Long-Running Memory, Log, Task & Client Cache Bounding (`orbit-daemon`, `orbit-relay`, `orbit-cli`, `orbit-shim`, `orbit-store`, `orbit-providers`, `orbit-client-core`, `apps/desktop`, `apps/apple`, `apps/macos`)**: ([#396](https://github.com/danielgaoyy/orbit/pull/396))
  - **Bounded IM Dispatch & Reliable Transport Backpressure**: replaced unbounded per-message Tokio task chains in `im_channels` with bounded per-key FIFO workers (`16` per key / `1,024` global budget), per-task panic isolation, generation-fenced channel lifecycle retirement (including transitive worker handoff barriers and CAS-safe epoch allocation on channel rebuilds), and explicit overload handling across Lark, Slack, Telegram, and Discord Gateway transports without silently acknowledging or dropping messages.
  - **Rotating Relay Logs & Bounded Shim/Sandbox Footprint**: routed foreground and background `orbit relay` logs through Orbit's `10 MiB × 6` rotating log writer (isolated from daemon OTLP wiring) with rate-limited rejection logging, compacted internal stdio/PTY broadcast frames with `Arc<str>`, enforced a `16 MiB` stdio ring byte budget with contiguous tail preservation and fail-closed `EvictedGap` recovery, and bounded `SIDE_PROBE_CACHE`.
  - **SQLite Retention, Maintenance & Daemon Registry Scaling**: capped terminal `schedule_runs` at `200` rows per schedule inside insert and finish transactions, switched `run_idle_maintenance` orphan subagent checks to a read-only recursive CTE loose index scan, separated static $O(V)$ family memoization from live dynamic checks in `idle_cleanup` alongside batched fail-closed `any_agent_foreground_busy`, and converted per-session/worktree lock registries and `MediaStreamRegistry` entries to `Weak`/RAII cleanup.
  - **Client Core, Desktop & Apple/macOS Long-Session Scaling**: shared `SessionInboundBus` wire payloads via `Arc`, added amortized $O(1)$ monotonic `CachedTimeline` coalescing (verified against a 2,500-step randomized differential oracle), bounded `HostMemoryState`, Desktop (`gitReposCache`, `sideQuestionsByScope`, `sessionCreatedPrs`), and macOS workbench caches with legacy/split-pane preservation and heartbeat reference stability, switched Apple stage segment totals to $O(1)$ delta accounting, and hardened Desktop stream coalescing, auto-git refresh gates, and ABA-safe file loading.

### Fixed
- **LSP Cancel-Safety, Archive Generation Races & Side-Thread Worker Continuity (`orbit-daemon`, `apps/desktop`)**: added RAII `pending` Drop guards and shared `LspFramedWriter` transport poisoning across request, notification, server-request reply, and shutdown paths so cancelled writes cannot leak entries or corrupt JSON-RPC framing; fenced `archive_agent` slot, deferred-finish, and `async_work_cache` cleanup behind the retired runtime generation; and ensured evicted/unhydrated `/btw` side threads do not spuriously force fresh worker forks on follow-up submission ([#396](https://github.com/danielgaoyy/orbit/pull/396)).

---

## [0.17.2] - 2026-12-29

### Added
- Orbit can now install and update Antigravity CLI (`agy`) in one click on supported macOS, Linux and Windows hosts. Orbit verifies the download against Google's SHA-512 manifest. ([#393](https://github.com/danielgaoyy/orbit/pull/393))

### Fixed
- Codex installs and updates now include the code-mode host, search tools and platform resources. If an older Orbit-managed installation cannot run commands, update Orbit on that host and run the Codex update once, even if the Codex version is unchanged. ([#393](https://github.com/danielgaoyy/orbit/pull/393))
- Remote Codex sign-in now strips terminal formatting from the verification link and device code and waits for both in the initial login response. Enter the device code in the browser. ([#393](https://github.com/danielgaoyy/orbit/pull/393))

---

## [0.17.1] - 2026-12-29

### Fixed
- **Accurate Cache Hit Telemetry, Estimated Fallback Isolation & Prefix Reset Visibility (`orbit-protocol`, `orbit-store`, `orbit-providers`, `orbit-daemon`, `orbit-ffi-uniffi`, `apps/desktop`, `apps/apple`, `apps/android`)**: ([#391](https://github.com/danielgaoyy/orbit/pull/391))
  - **Empty-Abort Guard & Measured Cache Isolation**: stopped aborted/restarted turns with zero assistant/thinking/tool activity from writing synthetic zero-cache fallback rows into `usage_ledger`, tagged genuine fallback estimates with `is_estimated = 1`, and isolated measured session `cache_hit_pct` / `latest_cache_hit_pct` from both estimated fallback rows and pre-migration empty-abort rows (keeping `PRAGMA user_version = 6` backward-compatible).
  - **Step-Level Latest Call Hit % & Cache Reset Detection**: added a shared `StepCacheTracker` across Antigravity, Codex, Claude, Pi, and ACP providers to track steady-state latest-call cache hit rates (`last_call_cache_hit_pct`) and count real prefix cache drops/resets (`cache_reset_count`) without false positives on cold starts, large tool reads, or Gemini block-alignment tails.
  - **Composer Telemetry Popover & Cross-Client Bindings**: surfaced **Latest call** cache hit % and **Cache resets** count in Desktop's `ComposerTelemetryPill` popover with synced `en`/`zh-CN`/`ja` i18n keys and regenerated UniFFI Swift & Kotlin bindings.

### Changed
- **macOS UI Polish, Thin-UI Rust-Core Convergence (Waves 0–4) & Repo-Wide Dead-Code Slimming (Wave 5) (`crates/*`, `apps/desktop`, `apps/apple`, `apps/macos`, `apps/ios`, `apps/android`, `apps/harmony`)**: ([#389](https://github.com/danielgaoyy/orbit/pull/389))
  - **Native macOS Display Polish**: added top stage scroll dissolve veil, contained long single-line step rows, and filled 15 trilingual (`en`/`zh-CN`/`ja`) composer placeholder strings.
  - **3-Bridge Rust-Core Convergence & Thin-UI Guardrails**: converged safety/shell-risk/notification rules, status-shelf formatting, account quota projections, stage activity waves & `/btw` reducers, WHATWG link/SSRF security classifiers, composer draft dispatch, workbench diff/hunk/BOARD/cron kernels, and Unicode math fallbacks into `orbit-client-core` across Tauri, UniFFI, and HarmonyOS N-API bridges, enforced by `scripts/check-thin-ui-guards.mjs`.
  - **Dead-Code Slimming**: removed 10,769 lines of verified zero-reference dead code across 173 files spanning Rust, Desktop, Apple, Android, and HarmonyOS.

---

## [0.17.0] - 2026-12-28

### Added
- **Unified `CommandKernel` v2, 5-Client Slash Parity, `ComposerStatusShelf` & Vertical Command Slices (`orbit-protocol`, `orbit-store`, `orbit-providers`, `orbit-daemon`, `orbit-client-core`, `orbit-ffi-uniffi`, `orbit-ffi-ohos`, `apps/desktop`, `apps/apple`, `apps/macos`, `apps/ios`, `apps/android`, `apps/harmony`)**: ([#387](https://github.com/danielgaoyy/orbit/pull/387))
  - **Single Rust Slash-Command Kernel & 5-Source Catalog (`query_slash_commands`, `resolve_slash_input`)**: unified slash-command ranking, alias/argument parsing, and execution planning across Desktop, macOS, iOS, Android, and HarmonyOS, merging `Built-in > Custom Command > Skill > MCP Prompt > Provider Runtime` with explicit namespace escape hatches (`/cmd:`, `/skill:`, `/mcp:`, `/provider:`), duplicate suppression, and capability-gated `SlashCommandInvocation` server expansion (`HostInfo.supports_command_kernel_v2`) preserving `<ATTACHED_CONTEXT>` attachments, quotes, and stacked skills.
  - **Zero-Config `/goal` & Plan-to-Goal Graduation (`Approve & /goal`)**: pre-inserts `GoalRunRecord` before driver spawn on `CreateAgent.goal_spec` (and atomically via `StartGoalAndPrompt` / queued `pending_goal_specs`) for prompt-cache-invariant `McpToolPack::Goals` exposure, closes the `all_criteria_passed` self-approval bypass via `HardenedCliGoalEvaluator` with post-`.await` mutation guards, supports 1-turn zero-criteria evaluator checks, isolates `heartbeat` and `monitor_*` wakeups from `goal.current_iteration`, surfaces inert `<5ms` `detect_suggested_verify_command` hints, and adds 1-click `Approve & /goal` on `PlanReviewCard`.
  - **Sub-Minute `@every` `/loop` Heartbeats, `/monitor` Timers & Unified `ComposerStatusShelf`**: extended `ScheduleEngine` with `@every <secs>s` (`30s..=86400s`) intervals and `±10%` anti-herd jitter, restart cursor preservation, and busy-session tick skipping without consuming `run_count` / `max_runs`, while consolidating active session goals, heartbeat loops, and armed conditional timers into a single-row `ComposerStatusShelf` across all 5 clients.
  - **Real `SessionMode::Plan` Enforcement, `48 KiB` `/review` Bundles & Hardened `/rewind`**: `/plan` and `/grill-me` lock `SessionMode::Plan` atomically (`force_queue_if_busy_non_plan` when busy) and persist pre-plan mode labels for automatic restoration on plan approval or rewind; `/review` expands `48 KiB`-bounded Git diff bundles (`Uncommitted`, `Staged`, `Branch`, `Commit`); `/rewind` surfaces `RewindSafetyWarnings` (shared-`cwd` Mission Workspace peers, shell command count, active child subagents), stops running turns before snapshot rollback, terminates post-cutoff child subagents, and aborts active goal verifications / releases `KeepAwakeCoordinator` leases via `GoalMonitorEngine::cancel_goal_for_rewind`.
  - **Multi-IDE Command Discovery, External MCP Prompts, Runtime Provider Commands & Desktop Command Dialogs**: discovers commands across `.orbit/commands`, `$ORBIT_HOME/commands`, `.claude/commands`, `.cursor/commands`, `.windsurf/workflows`, `.github/prompts/*.prompt.md`, `.opencode/commands`, and `~/.codex/prompts`; probes external MCP `prompts/list` and expands tag-neutralized `prompts/get` with workspace `.mcp.json` confinement; ingests live ACP `available_commands_update` and Claude `system.init.slash_commands` (`orbit.provider_slash_commands`, isolated by `acp_agent_id`); and ships `/context` Top-5 token consumer breakdown, `/doctor` provider readiness diagnostics, `/arena` isolated worktree fan-out, `/learn` uncollapsed frontmatter rule review, and `/btw` `Quote` + `Rule` actions.

### Fixed
- **Native `/compact [focus]` Routing, `/orbit` Worktree MCP Contract & Plan-Mode `/ask` Disambiguation (`orbit-protocol`, `orbit-providers`, `orbit-daemon`, `orbit-client-core`, `apps/desktop`, `apps/macos`)**: projected `/compact` badges cleanly without first-turn memory envelope wrapping, wired Pi `customInstructions`, Codex `thread/compact/start`, Antigravity `/compact`, and manual cooldown bypass, fixed `/orbit` `orbit_workspace(action="create", isolation="worktree")` with schema/enum contract tests, and prevented `/ask` from appearing checked while in `Plan` mode ([#387](https://github.com/danielgaoyy/orbit/pull/387)).

---

## [0.16.17] - 2026-12-27

### Changed
- **Wave-2 Native macOS 120Hz Stage, FFI Tail Segment Patching, On-Demand Workspace Watching, CLI Feature Slimming & Cross-Client Overhaul (`apps/macos`, `apps/apple`, `orbit-client-core`, `orbit-ffi-uniffi`, `orbit-daemon`, `orbit-store`, `orbit-cli`, `apps/desktop`, `apps/ios`, `apps/android`, `apps/harmony`)**: ([#385](https://github.com/danielgaoyy/orbit/pull/385))
  - **Native macOS 120Hz Stage Isolation & Workbench Throughput**: isolated per-turn observation via `@Observable OrbitStageTurnSlot` (eliminating $O(N)$ SwiftUI `body` fan-out on streaming deltas), wired `OrbitStageMarkdownCache` streaming `NSAttributedString` prefix caching + `OrbitMacStreamingTextPacer` integer budget & collapsed `>12`-line code fold short-circuits, unified wrapped code line numbers into a single-`NSTextView` `OrbitWrappedCodeGutterStyle`, added lazy `OrbitNativeDiffLazyStyleSpec` (`0` off-screen `NSAttributedString` allocations in SwiftUI `body` + 4,096-entry clock-stamped diff cache), throttled `/btw` `OrbitInspectorAsyncMarkdownView` (0ms-leading + 60ms-trailing) with closed-tab state eviction, shared `OrbitMacStreamTurnWindowing` (`>24` turns), and switched Code Editor highlighting to 0-based `highlightedLineSlots` with off-`@MainActor` symbol/LSP parsing.
  - **Incremental FFI Tail Segment Patching, Persistent `2 MiB` Worker Pool & Packed RGB Tokens**: added `StageTailSegmentPatchView` (`tail_segment_patch` + `known_tail_*` baseline hints) cutting active-turn streaming FFI payload cloning by `~98%`, monotonic `StageTurnView.turn_revision` (`OrbitStageStore.turnsEqualFast` $O(1)$ equality), packed `0x01RRGGBB` `fg_rgb` / `light_fg_rgb` syntax tokens across Apple & Android, persistent `2 MiB`-stack `OrbitCoreExecutor` worker threads with synchronous FIFO `.terminalInput` enqueueing, memoized provider catalogs, and zero-alloc `host_detail` agent projection.
  - **On-Demand Daemon Workspace Watching, CLI Binary Slimming & SQLite Compaction**: gated `WorkspaceWatcherManager` registrations strictly to workspaces with live active sessions (plus `".orbit-dev"` exclusion, eliminating thousands of idle kernel `inotify` watches), set Unix `2 MiB` Tokio daemon worker stacks, isolated `syntect` / `OrbitAppCore` / `media_server` behind `orbit-client-core/app-core` out of standalone `orbit-cli` alongside target-scoped `-C force-unwind-tables=no`, converted `list_local_descendant_subagents` to a single recursive CTE, skipped transient `ToolCallStatus::Running` FTS5 churn, indexed `provider_subagent_events.updated_seq`, and expanded `run_idle_maintenance` with orphan `provider_subagent*` sweeps, bounded FTS5 `'merge', 400`, and `shrink_memory()`.
  - **Cross-Client Desktop, iOS, Android & HarmonyOS Pipeline Optimizations**: completed 38-field `stabilizeHostDetail`, `areSidebarHostDetailsEqual` selector memoization, bounded LRU caches, and 64-line `HighlightedCodeChunk` memoization on Desktop; gated no-op fleet/host heartbeats and fast-pathed `describeTool` on iOS; enabled UniFFI `generate_immutable_records = true` + Kotlin 2.1 Compose stability config on Android; demand-gated `reloadWorkspaceFiles()` and coalesced `scheduleMarkAgentSeen` on HarmonyOS.

### Fixed
- **Linux Upgrade `(deleted)` Systemd Self-Heal & Reconnect Tombstone Linearization (`orbit-cli`, `orbit-client-core`)**: stripped Linux `/proc/self/exe` `" (deleted)"` suffixes in `resolve_self_exe()` across `orbit-daemon.service` and `orbit-relay-tunnel.service`, and linearized `pending_delete_guards` / `pending_archive_guards` / `pending_workspace_archive_guards` with SQLite `outbox` persistence via `in_flight_outbox_enqueues` across reconnect teardown ([#385](https://github.com/danielgaoyy/orbit/pull/385)).

---

## [0.16.16] - 2026-12-27

### Changed
- **Full-Stack Memory, CPU, SQLite FTS5, Noise E2EE, Cross-Client UI & Binary Size Overhaul (`orbit-daemon`, `orbit-providers`, `orbit-shim`, `orbit-store`, `orbit-crypto`, `orbit-protocol`, `orbit-relay`, `orbit-client-core`, `orbit-ffi-uniffi`, `orbit-ffi-ohos`, `orbit-cli`, `apps/desktop`, `apps/android`, `apps/ios`)**: ([#383](https://github.com/danielgaoyy/orbit/pull/383))
  - **Daemon Thread, FD & Background CPU Reduction**: replaced per-workspace `notify::RecommendedWatcher` spawns (`39+` OS threads & `120+` inotify/anon FDs) with a single multiplexed `WorkspaceWatcherHub`, gated Antigravity idle background history reconciliation behind active session counts and directory mtime deltas, coalesced high-frequency provider subagent progress frames (`80ms`), memoized zero-copy `SharedBroadcast` WebSocket encodings across fan-out subscribers, and added zero-allocation `Cow<str>` JSON text fast paths for Claude Code stream ingestion.
  - **Zero-Shadow SQLite 3.9+ External-Content FTS5 & Single-Tx Streaming Commits**: migrated `timeline_events_fts` and `client_timeline_fts` to zero-storage view-backed external-content FTS5 (`*_fts_src`, eliminating duplicate `*_fts_content` shadow tables while preserving SQLite `3.9+` compatibility and `PRAGMA user_version = 6`), fused streaming `timeline_events` appends with savepoint-isolated `shim_cursor` advancement into a single `IMMEDIATE` WAL transaction, and added 30-minute idle WAL checkpoint / `PRAGMA optimize` / bounded incremental vacuum maintenance.
  - **Headless `orbit-client-core`, FFI & Cross-Client UI Throughput**: decoupled `SidebarViewCache` invalidation from streaming-only revisions, added event-driven 60ms `ReplicaWriter` micro-batch coalescing with deterministic thread join on `OrbitAppCore::drop`, capped active RAM media cache under memory pressure, unlocked 3-phase versioned `(epoch, seq)` streaming markdown parsing, bounded `syntect` (`2048 B/line`) and `similar::TextDiff` (`80ms`/`15ms`) budgets, eliminated duplicate `StageTurn.timeline` vectors on segmented Desktop/Mobile bridges, attached/disposed xterm `WebglAddon` dynamically per active visible tab with 128 KiB tail retention, switched Desktop stage history pagination and incremental delta pulls to event-driven signals, and moved mobile image URL resolution and throttled `HostChanged` / `markAgentSeen` work off UI stutter paths.
  - **In-Place Noise E2EE, Batched Relay & `-15.5%` Static Binary Slimming**: eliminated `131 KiB/conn` scratch buffers in `orbit-crypto` via pre-validated in-place chunk sealing/opening, added `< 192 B` raw JSON fast-path framing on `encode_e2ee(true)`, batched 32-frame WebSocket flushes with 2 MiB worker stacks in `orbit-relay`, gated `diagram-renderer` (`resvg`/`tiny-skia`) out of standalone `orbit-cli`, and enabled `codegen-units = 1` on `[profile.release]` (shrinking the Linux `x86_64` `orbit` binary by `~9.0 MB` / `-15.5%`).

### Fixed
- **OverlayFS `/btw` Scratch Leak Cleanup & Turn-Spill / Startup-Status Races (`orbit-shim`, `orbit-providers`, `orbit-daemon`)**: cleaned up ephemeral `orbit-side-*` overlayfs scratch directories on `Drop` and daemon startup, bounded unlocked Phase C2 `.jsonl` turn-spill replay reads by the published `.manifest.json` count, and suppressed transient startup `Idle` flickers before an `Initializing` session's first prompt dispatches ([#383](https://github.com/danielgaoyy/orbit/pull/383)).

---

## [0.16.15] - 2026-12-25

### Fixed
- **Rust 1.101 Clippy Compatibility & Release Re-Cut (`orbit-client-core`)**: passed the `Copy` `card_for` closure by value in `stage_cache.rs` to satisfy Rust `1.101.0`'s `clippy::needless_borrows_for_generic_args` lint and re-cut the `0.16.14` macOS performance, streaming markdown, and `/btw` sandbox release ([#380](https://github.com/danielgaoyy/orbit/pull/380), [#376](https://github.com/danielgaoyy/orbit/pull/376)).

---

## [0.16.14] - 2026-12-25

### Changed
- **Native macOS Memory Footprint, Streaming Markdown & Stage UX Parity (`orbit-client-core`, `orbit-ffi-uniffi`, `orbit-store`, `apps/macos`, `apps/apple`, `apps/android`, `apps/harmony`)**: ([#376](https://github.com/danielgaoyy/orbit/pull/376))
  - **Cross-Layer Memory Reduction**: packed `HighlightedTokenView` colors into `u32` RGB values with `Arc`-shared code highlight cache entries, compacted `FfiStageTurn` payloads, tightened Rust/Swift cache budgets with `on_memory_pressure` eviction hooks, and fixed idle/memory-pressure timeline eviction so returning to evicted sessions preserves full history.
  - **Smooth Streaming Markdown & Unified Native Selection**: added incremental streaming markdown pacing (`OrbitMacStreamingTextPacer`) to prevent raw-markdown link/syntax flash during token streaming, unified native system text selection highlight across prose, code blocks, and large tables, and aligned `/btw` and Subagent surfaces with Main Stage rendering and Composer shelves (`OrbitMacComposerLiveWorkBarView`).
  - **Instant Session Switching, Zero-Flash Fast Scroll & Zero-Reflow Split Transitions**: decoupled Frame-0 progressive tail mounting from long-transcript windowing with directional lookahead (`OrbitStageViewportWindowPlanner`), pinned `NSScrollView` permanently to 100% Stage width while gliding the inner reading lane and Composer in lockstep across sidebar/inspector transitions, removed noisy inline subagent status cards, and fixed table/scroll-bottom clipping.
  - **Responsive Narrow/Wide Stage & Toolbar Ergonomics**: unified `OrbitStageLaneMetrics` responsive horizontal insets (`34pt` → `14pt`), auto-tucked the Outline Rail below `460pt`, added compact Composer footer controls below `360pt`, centered wide/narrow Composer & prose columns symmetrically, constrained the toolbar title breadcrumb dynamically to prevent divider overlap, and removed the redundant single-host update entry.

### Fixed
- **Antigravity `/btw` macOS Seatbelt TLS & Wire Model Resolution (`orbit-shim`, `orbit-providers`)**: allowed macOS TLS trust services (`com.apple.trustd.agent` / `com.apple.trustd`) and ancestor metadata reads inside `side_sbpl`, and resolved Antigravity wire model IDs and thinking effort before `session/set_mode("plan")` so `/btw` no longer fails with `plan model not specified` ([#376](https://github.com/danielgaoyy/orbit/pull/376)).
- **Native macOS Sidebar Update Pill State & Self-Updater Races (`apps/macos`)**: prevented `"Ready to relaunch"` from lingering after fleet-only daemon upgrades without a newer desktop release and guarded self-updater stage callbacks against stale async status overwrites ([#376](https://github.com/danielgaoyy/orbit/pull/376)).

---

## [0.16.13] - 2026-12-24

### Fixed
- **DeepSeek Harness (`dsh`) Live Model Discovery, Tuple Label Unwrapping & Adaptive Wide Model Picker (`orbit-providers`, `orbit-daemon`, `orbit-client-core`, `orbit-cli`, `apps/desktop`, `apps/apple-core`, `apps/macos`, `apps/harmony`)**: ([#377](https://github.com/danielgaoyy/orbit/pull/377))
  - **Live Startup Model Probing & Config-Fingerprint Cache Invalidation**: live-probe installed DeepSeek Harness (`dsh`) concurrently during daemon startup model discovery instead of caching fabricated fallback placeholders (`deepseek-v4-flash` / `deepseek-v4-pro`), and fingerprint DSH config files (`cordis.patch.yml`, `.credentials.yaml`) in `model-catalog-cache.json` so local model list edits invalidate cache automatically.
  - **Clean Cross-Client Tuple Label Display**: unwrap DSH opaque JSON `[provider, model]` tuple selectors into clean human-readable labels across Rust ACP parsing, Desktop (composer picker, tooltips, settings, usage, workflows), Apple (`OrbitAppleKit`, macOS composer/sidebar/overview), and HarmonyOS.
  - **Adaptive Wide Model Picker for Long Model Names**: automatically expand `ComposerModelPicker` and `ModelEffortPillPicker` on Desktop (`226px` → `304px`) and `OrbitMacModelEffortPopoverView` on macOS (`→ 296pt`) whenever a provider exposes long model names (such as `DeepSeek-V4.1-Flash-1214` vs `DeepSeek-V4.1-Flash-1214-DERISKED`) so sibling model variants never collapse to identical truncated prefixes.

---

## [0.16.12] - 2026-12-23

### Added
- **First-Class DeepSeek Harness (`dsh`, `@deepseek-ai/dsh`) ACP 1.0 Provider Support (`orbit-protocol`, `orbit-providers`, `orbit-shim`, `orbit-daemon`, `orbit-client-core`, `orbit-cli`, `orbit-ffi-uniffi`, `apps/desktop`, `apps/macos`, `apps/ios`, `apps/android`, `apps/harmony`)**: brings DeepSeek Harness to full feature parity with `codex` and `agy` across the entire Orbit fleet ([#374](https://github.com/danielgaoyy/orbit/pull/374)):
  - **ACP 1.0 Dialect Parity**: added `ProviderKind::Dsh` (`dsh --profile acp`, `ORBIT_DSH_BIN`), grouped `configOptions` parsing (`model` JSON `[provider, model]` tuples + `reasoning_effort` thinking options via `session/set_config_option`), `session/resume` & `session/close` lifecycle, first-prompt `[System Instructions]` injection, 1M context window `usage_update` occupancy, inline image attachments, and `@deepseek-ai/dsh` install/update recipes.
  - **Native Tool Details, Diff Synthesis & Permission Enforcement**: mapped DSH `kind: "other"` tools (`bash`, `read`, `edit`, `apply_patch`, `str_replace_editor`, `grep`, `glob`, `web_search`, `web_fetch`) to native Orbit tool cards with synthesized `FileEdit.unified_diff`, cached tool metadata to enrich minimal `{ toolCall: { toolCallId } }` permission prompts, mapped `SessionMode` to `DSH_PERMISSION_MODE` (`danger-full-access` / `read-only` / `workspace-write`), and added shell-wrapper-aware readiness probing.
  - **Zero-Mutation `/btw` Kernel Sandbox & Cross-Client Parity**: seeded an RAII ephemeral `$DSH_HOME` copy (static profile/credential config only, excluding `sessions/`) inside Linux `bwrap` alongside `DSH_PERMISSION_MODE=read-only` so `/btw` side sessions run cleanly without touching host `$DSH_HOME` or workspace files; synchronized UniFFI Swift/Kotlin bindings and UI metadata across Desktop, Apple (`OrbitAppleKit` / macOS / iOS), Android, and HarmonyOS.

---

## [0.16.11] - 2026-12-23

### Fixed

- **Previously paired devices** ([#372](https://github.com/danielgaoyy/orbit/pull/372)) — When a saved Cloudflare Quick Tunnel fails, desktop and mobile clients in Auto or Relay Only mode can find an encrypted replacement address without signing in or scanning a new code. Orbit checks the original host identity and pairing before saving the address. This requires a reachable remote host, its original pairing and fleet credentials, and a current recovery record.
- **Cloudflare tunnel recovery** ([#370](https://github.com/danielgaoyy/orbit/pull/370)) — The Quick Tunnel supervisor checks public connectivity even when the local relay is healthy. It rebuilds a lost registration with bounded retries and reports public health separately. Direct connections, SSH and named tunnels retain their existing behavior.

### Operator rollout

Deploy the [directory migration](services/cloud-sync-worker/README.md) and upgrade the remote daemons while they are reachable. Follow the [relay migration steps](deploy/README.md) to enable supervision on a legacy Quick Tunnel. The migration changes the hostname. Keep an independent access path until you have verified reconnection. Records refresh every 12 hours and expire after seven days without renewal. DNS propagation and registration can delay recovery.

---

## [0.16.10] - 2026-12-23

### Added
- **Zero-Click Local Auto-Connect, Live CLI Hot-Reload & One-Click User-Directory CLI Installer (`orbit-protocol`, `orbit-providers`, `orbit-shim`, `orbit-daemon`, `orbit-client-core`, `orbit-cli`, `apps/desktop`, `apps/macos`, `apps/ios`, `apps/android`, `apps/harmony`)**: end-to-end onboarding and post-install CLI friction elimination across the entire Orbit stack ([#366](https://github.com/danielgaoyy/orbit/pull/366)):
  - **Zero-Click Local Auto-Bootstrap & Transport Self-Healing**: added unified non-blocking `OrbitAppCore::ensure_local_daemon_ready_async` and `LocalBootstrapStatusView` across Tauri Desktop and Native macOS — attaches immediately to healthy loopback daemons with zero restarts, or atomically stages the bundled sidecar and runs `orbit daemon up`, while respecting explicit local-host removal (`KV_LOCAL_HOST_OPT_OUT`) and self-healing 401 secret rotations, port shifts, and crashed local daemons.
  - **Live Post-Connect CLI Discovery & Hot-Reload**: added `RefreshHostCapabilities` / `HostCapabilitiesUpdated` wire RPCs, binary-fingerprint model catalog cache invalidation, single-watcher CLI install directory detection, cross-host Fleet mesh capability broadcasts, stale-while-revalidate login-shell snapshots (`setsid -w` Bash `SIGTTIN`/`SIGTTOU` fix + guarded `~/.bashrc` sourcing), and expanded version-manager PATH discovery (`nvm`, `fnm`, `volta`, `bun`, `pnpm`, `mise`, `asdf`, `pyenv`, `go`, `deno`, `linuxbrew`, `nix`, managed tools) so CLIs installed after connecting load into new sessions with zero daemon or app restarts.
  - **Pure-Rust One-Click User-Directory CLI Installer**: installs Tier-A native binaries/archives (including official ACP Registry archives) and Tier-B isolated npm/uv CLIs (with private Node 22 / `uv` bootstrap) into `~/.local/share/orbit/tools` (`%LOCALAPPDATA%\Orbit\tools` on Windows, `<orbit_home>/tools` for isolated `--home`) with non-clobbering `~/.local/bin` links enabled by default, HTTPS + public-IP SSRF checks, SHA-256 verification, Zip-Slip/symlink-escape guards, streaming progress, cancellation, clean uninstall, and read-only sandbox re-exposure in `orbit-shim`.
  - **Minimalist 1-Step Welcome Guide, Inline Launchpad 0-CLI Install Card & CLI Polish**: replaced multi-step onboarding wizards with a 1-step Welcome Guide plus an inline 0-CLI Install Card on the main Launchpad and inline `[Install]`/`[Cancel]`/`[Uninstall]`/`[Sign in]` controls in Settings on Desktop & Native macOS; removed fabricated 3-provider empty-state placeholders; upgraded `orbit` CLI (`orbit status`, `orbit harness install [--no-local-bin]` / `uninstall`, hidden internal subcommands, real TTY UTF-8 QR code on `orbit pair`, optional `--provider` auto-selection & non-zero error exit on `orbit run`, fail-fast explicit `--listen`, persistent PATH in `deploy/install.sh`); fixed Composer `Quick Chat` & non-Git `"Local"` pill, macOS single-account Claude sign-in gating, Personal Agent 0-CLI guard, trilingual i18n, and removed dead HarmonyOS local-discovery buttons.

---

## [0.16.9] - 2026-12-23

### Changed
- **Consolidated macOS CI & Release Pipelines (`.github/workflows/`, `docs/`)**: merged parallel macOS jobs into single sequential `apple-ci-checks` (`ci.yml`) and `build-apple-release` (`release.yml`) jobs, eliminating runner queue starvation and reusing the compiled `orbit` CLI sidecar across both macOS DMGs ([#367](https://github.com/danielgaoyy/orbit/pull/367)).
- **Unified Native macOS Live-Swap Drag Reorder (`apps/macos`)**: extracted shared `OrbitLiveSwapMath`, `OrbitLiveSwapInterruptMonitor`, and `.orbitLiveSwapLiftSurface(...)` in `OrbitLiveSwapDrag.swift` and unified drag-to-reorder across the Composer Queue Strip, Sidebar (pinned conversations, same-scope conversations, and contiguous expanded project blocks while preserving cross-workspace drops), and horizontal Inspector Tabs ([#368](https://github.com/danielgaoyy/orbit/pull/368)).
- **Native macOS `/btw` & Subagent Main-Stage Parity (`apps/macos`)**: aligned `/btw` and Subagent toolbars, placeholders, and goal shelves with Main Stage by removing bespoke chrome (`Send to Main`, empty prompt cards, `...` menu, `Inherit session` chip, read-only bottom glass pill, and blocked recovery banner) ([#368](https://github.com/danielgaoyy/orbit/pull/368)).

### Fixed
- **Native macOS Update Check Fallback (`apps/macos`)**: falls back to a zero-rate-limit GitHub Releases 302 redirect check when Sparkle is not linked, replacing the placeholder `updates.orbit.dev` unavailable toast across Settings, Main Menu, Menu Bar HUD, and Command Palette via shared `store.checkForUpdatesWithFeedback()` ([#367](https://github.com/danielgaoyy/orbit/pull/367)).
- **Auto-Failover Mid-Switch Race (`orbit-daemon`)**: treated `ConversationFailoverStatus::Switching` alongside `is_quota_blocked()` in `switch_conversation_account_inner` and `propagate_global_account_switch` so automatic quota failover never misclassifies an in-flight quota switch as interrupting a healthy turn ([#367](https://github.com/danielgaoyy/orbit/pull/367)).
- **Cold `"default"` Slot Auth Fallback for `/btw` (`orbit-daemon`)**: fixed `Authentication required` when a conversation persisted `orbit.account_slot_id == "default"` on a cold host without a detected default slot while keeping live `"default"` shims authoritative ([#368](https://github.com/danielgaoyy/orbit/pull/368)).
- **Toolbar Status Dot Scaling Regression (`apps/macos`)**: kept native `isTemplate = true` SF Symbols untouched and overlaid a non-interactive `6×6` `OrbitToolbarToggleDotView` layer so status dots on Overview (`list.bullet`) and Inspector (`sidebar.right`) no longer shrink toolbar icons ([#368](https://github.com/danielgaoyy/orbit/pull/368)).
- **Mid-Turn Auto-Compaction Context Occupancy Refresh (`apps/macos`, `apps/desktop`, `orbit-providers`)**: tracked `latestCompactionSeqByScopeKey` plus a 10s visible foreground-running refresh loop on macOS, added `latestCompactionSeq` to Desktop `ContextOccupancyPill`'s `agentContextKey`, and emitted `usage_tracker.reset_context()` on Codex `contextCompaction` completion so Composer context usage updates immediately instead of staying stuck at 100% ([#368](https://github.com/danielgaoyy/orbit/pull/368)).

---

## [0.16.8] - 2026-12-23

### Changed
- **Release & CI Efficiency + `OrbitMac` Release Size Optimization (`scripts/`, `.github/workflows/`, `apps/macos`)**: streamlined GitHub-hosted release pipelines by reducing macOS runner fan-out (`5 -> 3`), tightening cache hygiene (`scripts/prune-gh-caches.py`), adding a pure version-bump CI fast-path (`scripts/ci-detect-changes.py`, `scripts/verify-release-gate.py`), and enabling `OrbitMac` Release optimization (`wholemodule`, `-Osize`, dead-code & non-global symbol stripping) ([#362](https://github.com/danielgaoyy/orbit/pull/362)).
- **Native macOS UX & Tahoe Liquid Glass Polish (`apps/macos`)**: unified Markdown body line-height parity (`bodyLineSpacing(compact:)`) across prose, rows, caches, and prewarmers; swapped Composer bottom toolbar groups (model/effort/context on the left, permission selector on the right) across Main Stage and Subagent/Peer views; standardized Liquid Glass button hover feedback via `OrbitLiquidGlassSurfaceModifier` and `orbitLiquidGlassCircle` while switching multi-control containers to `interactive: false`; collapsed the right side panel automatically when its last tab closes (`keepOpenWhenEmpty: false`); and routed image hyperlinks (including HTTP(S)/localhost) directly to native in-app image preview ([#364](https://github.com/danielgaoyy/orbit/pull/364)).

### Fixed
- **Safe Mid-Turn Account Switching & Dual-Client UX (`orbit-protocol`, `orbit-providers`, `orbit-store`, `orbit-daemon`, `orbit-client-core`, `orbit-ffi-uniffi`, `apps/macos`, `apps/desktop`)**: added `AccountSwitchTiming` (`DeferIfBusy` default, `InterruptNow`, `CancelPending`) and persisted `pending_switch_slot_id` with synchronized UniFFI/HarmonyOS contracts; unified per-agent `account_switch_lock` across switch, queued drain, and prompt dispatch paths; added Codex `mid_tool_loop` Tier-2 handoff fallback, atomic `InterruptNow` turn settlement with queued-prompt auto-drain and `(interrupted partial output)` handoff labeling, honest `no_pending_switch` cancel results, post-login `deferred` toast handling, inline defer-vs-interrupt controls on both macOS and Desktop, and Desktop `composer-quota-pill` selector memoization ([#364](https://github.com/danielgaoyy/orbit/pull/364)).
- **Mid-Turn Steer Delivery Ordering Race (`orbit-daemon`)**: promoted acknowledged mid-turn steers on `PromptDeliveryUpdated` regardless of `barrier_emitted` (which `acknowledge_without_activating` and `acknowledge_deferred_in_queue` also set) so `AgentMessageDeliveryUpdated` buffers strictly behind its unfinalized `UserPrompt` (`pitfall_23`) ([#364](https://github.com/danielgaoyy/orbit/pull/364)).

---

## [0.16.7] - 2026-12-22

### Added
- **Multi-Account Smart Scheduling, Targeted Reset Wake-Up & Cross-Client Transparency (`orbit-protocol`, `orbit-daemon`, `orbit-ffi-uniffi`, `OrbitAppleKit`, `apps/macos`, `apps/desktop`)**: end-to-end multi-account usability and quota-saving scheduling across daemon, FFI, macOS, and Tauri Desktop ([#359](https://github.com/danielgaoyy/orbit/pull/359), [#360](https://github.com/danielgaoyy/orbit/pull/360)):
  - **Exhausted-Slot Skipping & `SoonestReset` Strategy**: added `AccountSelectionStrategy::SoonestReset` ("Save Quota / 即将重置优先") with an SSOT 3-bucket burn-before-reset ranker (`orbit-protocol::rank_account_slot_candidates`, independent `>= 15%` short and `>= 10%` weekly headroom floors, mirrored in Swift and TypeScript); all strategies (`DefaultSlot`, `LeastUsedWeekly`, `SoonestReset`) skip exhausted, cooling-down, auth-required, and `Paused` slots across new sessions, subagents, failover candidates, and `TaskRouter`, including exhausted project-pinned draft fallback while preserving explicit per-chat manual picks.
  - **Per-Slot Roles & Concurrency Load Balancing**: added `AccountSlotSchedulingRole` (`Auto`, `Standby` overflow-only, `Paused` manual-only) persisted in `AccountFailoverPolicy::slot_roles` plus `live_running_counts_by_provider_slot` concurrency awareness so parallel subagents distribute across healthy accounts.
  - **Targeted `resets_at + 15s` Auto-Recovery Wake-Up**: added `schedule_next_account_reset_wakeup` in `orbit-daemon` to re-probe newly reset exhausted slots immediately, clear self-recovered `AllExhausted`/`OfferAvailable` failovers, and safely auto-resume or auto-switch non-archived, non-running quota-blocked sessions & `/goal` runs under confirmed `AutoAfterOptIn` (with duplicate-replay, archive-resurrection, and anti-spin guards).
  - **Multi-Account Composer, Sidebar & Settings UX**: added compact Composer account switcher pill with project-level account pinning, inline reset countdowns, role badges & selectors, `< 10%` low-quota soft warnings, 3-way strategy picker, live next-conversation account prediction, ready/total availability indicators, and synchronized UniFFI Swift/Kotlin/HarmonyOS DTO contracts.
- **Native macOS Unified Conversation Surface, Native AppKit Diff Table & Tahoe Workbench Overhaul (`apps/macos`, `OrbitAppleKit`)**:
  - **Unified Conversation & Composer Shell**: consolidated Main Stage, Subagent, Peer Split, and `/btw` Side Question views onto shared `OrbitMacConversationSurface` and `OrbitMacUnifiedComposerShell`, preserving full Composer controls, Tahoe Liquid Glass surfaces, and scoped queued-prompt restore.
  - **Pure AppKit `OrbitMacNativeUnifiedDiffTableView`**: rebuilt Review Workbench unified diff on recycled `NSTableView` + synchronous `OrbitNativeDiffSyncClipView` for zero-jitter sticky line-number gutters, viewport-pinned hunk/hover bars, dynamic hosted-card sizing and in-place live updates for comments & patrol findings, and `[` / `]` hunk keyboard navigation.
  - **Tahoe Inspector, Launchpad, Terminal & Stage Polish**: upgraded right-panel tabs into a native Liquid Glass toolbar strip with Launchpad back/close navigation, streamlined Terminal headers with persisted custom tab titles, aligned live GPU subagent avatar animations across Overview & Stage, unified blue text selection, and refined deliverable cards & relative timestamps ([#359](https://github.com/danielgaoyy/orbit/pull/359), [#360](https://github.com/danielgaoyy/orbit/pull/360)).

### Fixed
- **Sidebar Unread Dot Accuracy, Split Transition Smoothness & Dual-Review Hardening (`orbit-daemon`, `orbit-client-core`, `apps/macos`, `apps/desktop`)**: fixed persistent completed unread dots after viewing conversations, eliminated jump-to-bottom button mount jank and split-pane resize stutter, throttled streaming `MarkAgentRead` acknowledgements, fixed macOS Settings typed-FFI cooldown mapping, guarded ordinary account switcher clicks from silently setting `resumePartialTurn: true`, fixed Review inline comment input refresh & clipping, and fixed headless 1x display alignment in macOS sticky-gutter tests ([#359](https://github.com/danielgaoyy/orbit/pull/359), [#360](https://github.com/danielgaoyy/orbit/pull/360)).

---

## [0.16.6] - 2026-12-21

### Changed
- **Native macOS 120Hz Scroll Physics, Pagination Pre-Warming & Stage Pipeline Optimization (`apps/macos`, `OrbitAppleKit`, `orbit-client-core`)**: aligned native trackpad/wheel scrolling across all scrollable surfaces with Tauri WebKit (`1.0×` native trackpad curve, `40pt` discrete wheel step, zero duplicate event dispatch, global live-scroll hover gating), tightened pagination bursts (`pageSize = 10`, overscan `10/10`) with pre-commit Markdown/code/TextKit cache pre-warming, and eliminated Rust/Swift hot-path overhead ([#356](https://github.com/danielgaoyy/orbit/pull/356), [#357](https://github.com/danielgaoyy/orbit/pull/357)):
  - **Rust `orbit-client-core` Stage Cache Hot Path**: replaced per-read O(Fleet) `collect_parents_with_running_subagents` with zero-allocation `agent_has_running_subagents`, added O(1) `turn_ids_by_turn` / `turn_id_to_indices` reverse indexing for incremental turn projection, added O(1) armed-timer/active-goal checks under write lock, and filtered noisy `Search` and foreground running `Shell` stdout chunks from auxiliary rebuilds.
  - **Non-Visual Liquid Glass & `@Observable` Optimizations**: preserved authentic macOS 26/27 Liquid Glass on user prompt bubbles (`interactive: false` + alpha `.mask` fade when clamped), inline `<agent-embed>` subagent cards, artifact cards, and hover-only media expand pills while lowering `longTranscriptWindowThreshold` (`48 → 20`), lazily mounting hover-only prompt/footer controls with `0pt` height shift, caching plain prose `NSAttributedString`s in `OrbitStageMarkdownCache`, isolating `@Observable` reads across Composer shelves / model picker / fleet store, adding shared chunked `URLSession` favicon loading, and wiring scope-eviction cleanup for browser surfaces.

### Fixed
- **macOS 26/27 Tahoe Right Side Panel Occlusion, Nested Disclosure Inertia & Multi-Account Quota Pill (`apps/macos`, `OrbitAppleKit`, `orbit-daemon`)**:
  - **Right Side Panel Rendering & Toolbar Tracking**: switched `inspectorSplitItem` from `NSSplitViewItem(inspectorWithViewController:)` to `NSSplitViewItem(viewController:)` (`holdingPriority = 260`) to eliminate Tahoe `NSGlassEffectView` washout, moved to custom `ToolbarID.workbenchTrackingSeparator` so Overview & Actions stay right-aligned when collapsed and flush to divider 1 when expanded, enabled `clipsToBounds = true` on `OrbitCodeEditorGutterRulerView` and its `NSScrollView` with `rect.intersection(bounds)` clipping so Tahoe's oversized `_NSRulerContentView` dirty rect never blankets code text or headers, raised split minimums (`680 / 320`), capped tab titles (`168pt` + tooltip), and added loading/empty states for subagent & peer split panes ([#357](https://github.com/danielgaoyy/orbit/pull/357)).
  - **Nested Disclosure Scroll, Composer Shelves, Multi-Account Quota & Draft Clear**: fixed scroll inertia/momentum and scroll-top resets in expanded step disclosures, preserved mid-turn compaction expansion above dividers, fixed inline diff collapse and Composer shelf hover clipping, fixed multi-account & model-pool quota pill resolution (`OrbitMacSidebarQuotaPill`), and wired multi-device Composer draft clearing ([#356](https://github.com/danielgaoyy/orbit/pull/356), [#357](https://github.com/danielgaoyy/orbit/pull/357)).

---

## [0.16.5] - 2026-12-21

### Added
- **Native macOS Two-Layer AppKit Text Selection & Tahoe Liquid Glass Polish (`apps/macos`, `OrbitAppleKit`)**: upgraded conversation reading, status chrome, and Overview ergonomics across the native macOS client ([#354](https://github.com/danielgaoyy/orbit/pull/354)):
  - **Two-Layer Cross-Paragraph & Cross-Block Text Selection**: Layer 1 (`OrbitMacRichProseBlockView`) merges contiguous prose blocks (`heading`, `paragraph`, `listItem`, `blockQuote`) into one unified AppKit `NSAttributedString`; Layer 2 (`OrbitStageCrossBlockSelectionCoordinator`) coordinates drag selection and `⌘C` across prose segments, syntax-highlighted code blocks, markdown table cells, and user prompt bubbles with pre-attach mount discovery and click-outside deselection.
  - **Optical Vertical Line Centering & 0pt Code Gutter Alignment**: introduced shared `OrbitTextLineMetrics` (`lineSpacing = 0` + `minimumLineHeight` + optical `baselineOffset`) centering CJK/Latin prose and monospace code cleanly inside AppKit selection rects (`0.0pt` vertical delta), paired with symmetric inline-code pill insets and pixel-aligned `OrbitMacCodeLineNumberGutterView`.
  - **macOS 26 Tahoe Floating Liquid Glass Chrome & Link Previews**: replaced full-width translucent status bars with compact floating Liquid Glass status pills (`OrbitMacConnectionStatusBanner`), removed the header busy green dot and added `OrbitToolbarTitleAndBranchLayout` so branch pills hug content without swallowing titles, upgraded Overview to floating Liquid Glass with bleed pass-through hit testing and SSRF-hardened HTML/favicon link previews (`OrbitOverviewLinkMetadataService`), and expanded trilingual (`en`/`zh-Hans`/`ja`) Stage & `Localizable.xcstrings` localization.

### Fixed
- **macOS Instant 0ms Composer Clear, Lossless Rollback & Sidebar Switch Latency (`apps/macos`, `OrbitAppleKit`)**: synchronously captures and clears active Composer text, slash directives, inline mentions, and rich attachments on submit (`beginComposerSubmission`) before waiting for daemon `Ack` (matching Tauri Desktop & iOS), dispatches in-memory `composePrompt` on `.userInteractive`, scrolls immediately to bottom, and losslessly restores/merges concurrent follow-up typing via `OrbitComposerDomainStore.restoreDraft` on RPC failure without clobbering switched scopes; reduced conversation switch latency via single-hop `OrbitStageStore.openAndRefreshDelta`, turn-height estimation & LRU caching, instant-select sidebar click/drag bridge, and non-restarting progressive tail backfill ([#354](https://github.com/danielgaoyy/orbit/pull/354)).

---

## [0.16.4] - 2026-12-20

### Added
- **3-Pass Native Apple Stack Architecture, 120Hz Scroll Physics & Zero-Monolith Modularization (`OrbitAppleKit`, `apps/macos`, `apps/ios`, `orbit-ffi-uniffi`)**: comprehensive three-pass deep overhaul across Orbit's Apple native stack ([#352](https://github.com/danielgaoyy/orbit/pull/352)):
  - **macOS 120Hz Scroll Physics & Zero-CPU CoreAnimation**: replaced all SwiftUI `.repeatForever` loops with GPU-composited `CABasicAnimation` `CALayer` views (`OrbitMacScrollPhysics.swift`), dropping resting `OrbitApp` CPU from `50.5%` to `0.0%`; calibrated AppKit `NSScrollView` discrete scroll step (`10pt → 40pt`) to match WebKit/Tauri, eliminated horizontal axis-lock traps across nested horizontal scroll views, gated live-scroll hover/tooltip monitors, and throttled mid-scroll outline/windowing updates.
  - **Desktop Settings FFI Getters & Shared Apple Primitives**: exported `list_profiles_json` and `get_orchestration_config_json` from `OrbitDesktopCore` (with synchronized Swift/Kotlin bindings) unlocking full **Providers → Runtime** and **Agent Profiles** editing; extracted shared `OrbitTableGridLayout`, unified `OrbitSvgPathCompiler`, `.localStore` fast-lane `OrbitCoreExecutor`, and memory-pressure cache purge hooks into `OrbitAppleKit`; introduced 120Hz virtualized `OrbitVirtualizedDiffTableView` / `OrbitCodeTableView` with cached `CTLine` rendering on iOS.
  - **Zero-Monolith Apple Codebase**: decomposed all non-generated Swift monoliths `>= 1,150L` across `OrbitAppleKit` (63 files), `apps/macos` (293 files), and `apps/ios` (172 files) into focused domain modules while preserving public API and guardrail compatibility.
- **Native macOS Stage Tables, Composer Queue, Lightbox, Avatars & Multi-Device Sync (`apps/macos`, `OrbitAppleKit`)**: replaced collapsing SwiftUI `Grid` markdown tables with finite column-width `OrbitTableGridLayout`, upgraded queued prompt live-swap drag reorder & multi-format clipboard image staging, unified `OrbitMacComposerScrollView` across Main/Mini/`/btw` composers, aligned native Lucide icons & subagent animal avatar motion rigs, and closed UI preference / Cloud Sync / Personal Agent briefing multi-device sync gaps ([#351](https://github.com/danielgaoyy/orbit/pull/351)).

### Fixed
- **macOS Stage Scroll Pinning, Upward-Scroll History Prepend Stability & Composer Bottom Veil (`apps/macos`, `OrbitAppleKit`)**: eliminated upward-scroll history pagination jumps by preserving live trackpad inertia across `willStartLiveScrollNotification`, replacing index-based `visibleTurnRange` with key-stable `OrbitVisibleTurnWindow` (`OrbitStageStore.turnIndex(forKey:)`), and stabilizing anchor turns across multi-pass SwiftUI layout refinements (`OrbitPrependAnchorState`); fixed the "Sticky 24pt Trap", step auto-collapse unpinning, and macOS 15 Settings sheet dismissal unmount; eliminated phantom top dock spacing, the transparent text-snap gap above the Composer/Plan Shelf, and right-edge vertical scrollbar overlap in `OrbitMacStageBottomFadeMaskOverlay` ([#350](https://github.com/danielgaoyy/orbit/pull/350), [#352](https://github.com/danielgaoyy/orbit/pull/352)).
- **Apple Security Hardening, Multi-Host Workbench Isolation & iOS Contrast/Stability (`OrbitAppleKit`, `apps/macos`, `apps/ios`)**: hardened `OrbitShellRiskAnalyzer` against piped/compound/escape/subcommand bypasses in `Approve All Safe`, fixed `OrbitKeychain` master-key overwrite race & `0o600`/`0o700` fallback permissions, eliminated $O(2^N)$ plugin markdown ReDoS, enforced strict safe external URL routing & SVG CSP, and tagged secret clipboard copies as Concealed/Transient; enforced strict `(hostId, cwd)` scoping across all 12 macOS Inspector workbenches, fixed `runInlineAiEdit` deadlock, `pruneRemovedHosts` full eviction, `opt_* → ag_*` optimistic agent reconciliation, CJK IME draft preservation, VT100 `CSI 2 J`/cursor/paste/scrollback bugs, and macOS Settings multi-host isolation; fixed iOS `pendingPlanApproval` drops, cross-host `StickyDecisionDock` batch approvals, Live Activity lock-screen preservation, off-main FFI execution, and Dark Mode invisible button contrast defects ([#352](https://github.com/danielgaoyy/orbit/pull/352)).

---

## [0.16.3] - 2026-12-19

### Changed
- **Activity-Aware Subagent Orchestration & Unbounded Execution (`orbit-daemon`, `orbit-protocol`, `apps/desktop`, `apps/harmony`)**: replaced preset wall-clock subagent and workflow timeout defaults with unbounded-by-default execution backed by shared activity-aware liveness monitoring and repeated-failure loop detection ([#348](https://github.com/danielgaoyy/orbit/pull/348)):
  - **No Preset Wall-Clock Limits in LLM MCP Schemas & Workflows**: removed `max_duration_secs` and `timeout_seconds` from LLM-facing `create_agent`, `send_agent_prompt`, and `spawn_workspace_peer` Core MCP schemas (preserving wire/RPC compatibility for programmatic callers), aligned `WorkflowEngine` (Batch CSV, DAG, Best-of-N) with `/goal` by defaulting `DEFAULT_STEP_TIMEOUT_SECS = 0` / `DagStepSpec.timeout_secs = 0`, and paused explicit programmatic `max_duration_secs` countdowns during `AwaitingPermission` and `Waiting` states.
  - **Shared Activity-Aware Stall Watchdog & Loop Guard (`liveness.rs`)**: added `OrchestrationConfig` knobs (`subagent_stall_warn_secs = 300`, `subagent_stall_pause_secs = 1800`, `subagent_loop_warn_threshold = 5`) synced across Desktop & HarmonyOS DTO contracts; tracks live `TimelineLive` and `AgentUpdated` progress events across `FinishSubscriptionManager`, `wait_barrier`, and `WorkflowManager` while exempting `Initializing`, `AwaitingPermission`, `Waiting`, pending async work, and suspended wait-barrier slots; emits non-destructive `<orbit-system>` stall/loop advisories (`subagent_stall_warning` / `subagent_loop_warning`) without killing workers and interrupts only genuinely wedged turns cleanly (`subagent_stall_paused`) while preserving transcripts and worktree edits.
  - **Activity-Aware `orbit_agent(action="wait")` Checkpoints & Telemetry**: defaulted `orbit_agent(action="wait")` to activity-resetting `idle_timeout_seconds = 120` (up to the `1800s` transport ceiling) when `timeout_seconds` is omitted, returning `checkpoint_reached: true`, `workers_killed: false`, and per-worker `outcome: "still_running"` enriched with `last_activity_secs_ago`, `active_tool_name`, `is_making_progress`, `stall_suspected`, and `repeated_failure_count`.

---

## [0.16.2] - 2026-12-19

### Added
- **Native macOS Settings Polish, 120Hz Conversation Stage Optimization & Complete Right Inspector Overhaul (`apps/macos`, `OrbitAppleKit`, `orbit-client-core`)**: comprehensive visual, performance, and workbench parity upgrade across the native macOS client ([#343](https://github.com/danielgaoyy/orbit/pull/343)):
  - **Native Settings & Tahoe Liquid Glass Polish**: aligned Settings modal sheet dimensions (`1180×820`) and sidebar width (`240pt`) with Tauri Desktop, replaced blue icons with 16 monochrome semantic SF Symbols, and upgraded Inspector/Overview toolbar controls to native `NSToolbarItem` buttons for authentic macOS 26 Tahoe Liquid Glass pill grouping.
  - **8-Layer Conversation Stage 120Hz Performance Pass**: added FNV-1a streaming markdown incremental prefix caching and bounded LRU caches in `orbit-client-core`, granular `@Observable` subscription isolation, `OrbitMacAppVisibilityState` occlusion/app-hide timer gating, cached Markdown/Code/Math/Diagram/ImageIO pipelines, main-queue Stage observation sync eliminating empty-state latency, and `⌘G`/`⌘⇧G` stage find stepping.
  - **10-Module Right Inspector & Workbench Overhaul**: global `320–1400pt` width persistence, narrow-viewport collapse (`<800`/`>=824`) + dual-sidebar yield, zero-flash scope switching, Draft Scope (`__draft__`) promotion/cleanup lifecycle, tab pinning/MRU/index-0 drag indicators/overflow menu/dirty-file sheet guard, Launchpad keyboard flow & URL detection, conflict-free Terminal/Editor/Browser shortcut routing, aligned Side-by-Side Diff with intraline word-diffs/Shift+Click multi-line comments/Liquid Glass Find-in-Diff (`⌘F`)/expandable context gaps/inline Patrol/Git Branch Switcher, Files keyboard nav/drag-reparent/Finder drop, Code Editor LSP Quick Fix (`⌘.`)/Server status & restart/Go-to-Line (`⌃G`)/Symbol Outline (`⌘⇧O`)/breadcrumbs/Markdown Split/O(log N) cursor & viewport highlighting, Terminal CJK IME/VT100 `\r`+EL+Alt-Screen/O(1) line index/off-main link scan/resizable 2–4 splits, Side Question (`/btw`) `32pt` sync header/split Same-Dir vs Worktree Promote/Liquid Glass composer with model override & attachments/Overview aggregation, per-tab Artifact caching & revision diff + MCP 300ms clickjack lock, true live `WKWebView` popout reparenting & preview tunnels popover, color-preserving Scripts ANSI scrollback, and cached Board parsing.

### Fixed
- **Mesh Broadcast Storm Suppression, Orphan Zombie Token Cleanup & Persistent Retired-Mesh Fence (`orbit-daemon`, `orbit-store`, `orbit-client-core`, `orbit-cli`)**: closed all remaining Relay / VPN traffic amplification and cross-host zombie Fleet resurrection paths after `v0.16.1` ([#344](https://github.com/danielgaoyy/orbit/pull/344)):
  - **Daemon-to-Daemon Mesh Broadcast Filtering (>98% Idle Relay Egress Cut)**: suppressed ~25 UI-only daemon broadcasts (`WorkspaceFilesChanged`, `ArtifactUpdated`, `WorkspaceBoardUpdated`, `ComposerDraftUpdated`, `QuotasUpdated`, etc.) and `Hello` `ComposerDraftsSnapshot` on both Scoped `MeshToken` sessions and legacy Master-secret `daemon-mesh-*` peer links; added bounded `MeshAgentLifecycleFingerprint` deduplication for streaming `AgentUpdated` ticks while preserving immediate delivery of real lifecycle transitions (`Running`/`Idle`/`AwaitingPermission` per `request_id`/`Error`/`Closed`, `attention`, `has_pending_async_work`, `waiting_on`, `archived`); stopped tracking legacy `daemon-mesh-*` peer links in `active_session_meshes`.
  - **Unified `connected_hosts ∪ mesh_tokens` Cleanup & Auth-Heal Ranking**: deduplicated active `mesh_tokens` per `(mesh_id, peer_host_id)` and revoked self-peer tokens; built a unified per-mesh peer inventory across both `connected_hosts` and active `mesh_tokens` so orphan inbound `fleet_*` token shells (0 `connected_hosts` rows) and auth-healed timestamp-inverted zombie subsets are retired into the active Fleet on startup and `SyncMeshMembers` while preserving multi-tenant isolation.
  - **Persistent `retired_meshes` Fence & Client Auto-Convergence**: added SQLite `retired_meshes (from_mesh_id -> to_mesh_id)` persistence with chain resolution; rejected `IssueMeshToken`, `SyncMeshMembers`, and `AddConnectedHost` for retired meshes with `RpcError { code: "mesh_retired" }` (blocking resurrection even from un-updated clients); added `request_by_id_raw` / `correlated_host_rpc_raw` so upgraded clients encountering `mesh_retired` automatically adopt the canonical replacement mesh, invalidate stale cached tokens, re-send scoped `Hello`, and trigger Cloud Sync.
  - **Fleet Mesh Health in `orbit doctor`**: added local `Fleet Mesh` diagnostics (distinct meshes, connected hosts, active mesh tokens, retired meshes, and duplicate-mesh warning) to `orbit doctor` and `orbit doctor --json` without creating files in uninitialized homes.

---

## [0.16.1] - 2026-12-19

### Fixed
- **Zombie Relay Session Leaks, Duplicate Fleet Cleanup & Stale Relay Pruning (`orbit-client-core`, `orbit-daemon`, `orbit-store`, `orbit-cli`)**: eliminated Relay / VPN traffic amplification from leaked sessions, duplicate Fleet meshes, and accumulated defunct relays while automatically self-healing pre-upgrade databases on startup and sync ([#340](https://github.com/danielgaoyy/orbit/pull/340)):
  - **Zero-Leak `HostSessionHandle` Lifecycle**: added RAII `SessionShutdownGuard` and `PeerBridgeCancelGuard` plus explicit `HostMemoryState::replace_session` teardown across all reconnect, disconnect, host-removal, route-reconfig, logout, media-lane, and race-loser paths so old Relay/Direct/SSH tunnels never linger in background tasks.
  - **Automatic Duplicate & Zombie Fleet Cleanup**: updated `MigrateMeshScope` to atomically delete retired `connected_hosts` & `mesh_tombstones`, abort obsolete `LiveHostLink` tasks, revoke old `mesh_tokens`, and disconnect live peer token sessions; added `OrbitStore::cleanup_duplicate_and_zombie_fleets` on daemon startup (`start_all`) and `SyncMeshMembers` to deduplicate same-mesh entries, prune legacy `"default"` shadow rows, and safely migrate & retire strictly older peer-subset zombie `fleet_*` meshes without affecting legitimate multi-tenant isolation; auto-queues migration on client startup if `KV_LOCAL_FLEET_ID` drifted from canonical `fleet_id`.
  - **Stale Relay Pruning & Backoff Hardening**: added `SyncedFleetNetwork.primary_relay_cleared_at_ms` and `MAX_SYNCED_RELAY_URLS = 4` so Cloud Sync stops blindly unioning dead relays or resurrecting explicitly cleared relays; capped relay dial candidates (3, 1s stagger), fixed exponential backoff in daemon `outbound_relay_loop` (2s→60s) and `LinkTask` (60s transport / 15s→900s auth), prevented parallel 600ms `OnlineRelay` Peer-Bridge double-Relay races against Relay-capable targets, cleared sticky `last_route_was_relay` on network switches, and stopped `cloudflared` tunnel services on `orbit relay down`.
- **Session Sovereignty Hardening for Detached & Headless CLI Spawns (`orbit-daemon`, `orbit-cli`, `orbit-client-core`, `apps/desktop`)**: prevented detached runners (`systemd-run --user`, `nohup`, `cron`) and child processes stripping `$ORBIT_AGENT_ID` from leaking sidebar-visible `SessionTier::Conversation` threads and leaf project directories ([#339](https://github.com/danielgaoyy/orbit/pull/339)):
  - **CLI Caller Lineage & Headless Automation Default**: added home/server-scoped Linux `/proc/<ppid>/environ` ancestor recovery (`resolve_cli_caller_context`) across `orbit run`, `send`, `fork`, `agent fork`, `schedule`, `heartbeat`, `profile`, and `mcp`; added `--parent <agent_id>` and `--conversation` flags to `orbit run`/`fork`; defaulted non-interactive headless `orbit run` without `$ORBIT_AGENT_ID`/`--parent`/`--conversation` to hidden `background = true` (`SessionTier::Automation`) and headless `orbit fork` to bind under `source_agent_id`; blocked `--conversation`, `--auto-approve`, and mismatched `--parent` spoofing for active non-router agents.
  - **Server-Side Wire Enforcement & Sidebar Filtering**: sanitized untrusted `orbit.role`, `orbit.session_tier`, and `orbit.routed_by_*` labels on wire `CreateAgent`; shared server-side `max_subagent_depth` and parent `SessionMode` authority ceiling checks onto wire `CreateAgent`/`ForkAgent`; prevented background/automation runs from stamping `last_human_prompt_at`; excluded `SessionTier::Automation` uniformly across Rust `sidebar.rs` and Desktop `sidebar-model.ts`.
  - **MCP-First Orchestration Guidance**: updated bundled `orbit` skill (`SKILL.md`), MCP `initialize.instructions`, and `<orbit_mcp_orchestration>` to require Orbit MCP `create_agent` inside active sessions and `--parent "$ORBIT_AGENT_ID"` when detached scripts must invoke `orbit run`.

---

## [0.16.0] - 2026-12-19

### Added
- **Full Native macOS 26 (Tahoe) Feature Parity (`apps/macos`)**: completed end-to-end feature alignment of Orbit's native AppKit/SwiftUI macOS desktop client against every module of the Tauri desktop app, engineered natively with Liquid Glass chrome, 120Hz rendering discipline, and zero webview wrappers ([#337](https://github.com/danielgaoyy/orbit/pull/337)):
  - **App Shell, Modals & Multi-Host Fleet Sidebar**: native in-window modal Settings sheet (`beginSheet`), P0 fail-closed approval notifications (`ORBIT_REVIEW_ONLY_CATEGORY`), live MenuBar HUD, Sparkle 2 updater, Command Palette / Quick Open (`⌘K`/`⌘P`), onboarding & workspace modals, native AppKit source-list row heights, cold-launch auto-select with strict no-op re-click, `@host:`/`@provider:` filtering, and drag-and-drop workspace payloads.
  - **Conversation Stage, Rich Media, Outline & Overview**: exact `NSScrollView` bottom pinning (eliminating bottom upward bounce), deterministic Rust-paginated `VStack`, fail-closed `XMLParser` SVG & MathML sanitizers (blocking XSS/XXE/DTD), Mermaid/Graphviz/KaTeX/AVKit/PDFKit renderers, leading-edge pure-scroll Outline Jump Rail (without altering turn backgrounds/layout), Plan/Approval/Failover decision docks, and depth-8 Overview plus 304pt docked Personal Agent briefing rail.
  - **OmniComposer & Voice Dictation**: docked Plan/ToDo & Goal shelves above the composer, Queue strip, 6-group `/` slash menu with semantic SF Symbols on every command, rich 10-kind `@` mentions & symbols, unified cascading model/ACP/Hermes picker, bidirectional cross-device live draft & config sync, native Voice dictation (`AVAudioEngine` + `SFSpeechRecognizer` with audio-input entitlements), and MiniComposer.
  - **Complete 12-Tab Workbench / Side Panel**: Git Review (hunk staging, stash, 3-way conflict resolution, PR & patrol), Files Explorer, TextKit 2 Code Editor (7-endpoint LSP, inline AI edit, UTF-16 FIM), multi-slot styled ANSI + OSC 133 Terminal, scope-isolated multi-thread `/btw`, Subagent lineage, Peer Split, Mission Board, Scripts, sandboxed Artifacts & SEP-1865 MCP Apps bridge, live CDP Browser, and Workspace Plugins AST UI.
  - **Settings (16 Destinations), 4-Tab Automations & Trilingual Localization**: all 4 Settings groups with independent scoped host switcher and trilingual row-level search, Swift Charts usage analytics & guided multi-account/Hermes OAuth/API login, 4-tab Automations (Schedules/Triggers/Live Runs/3-Mode Workflows + Apply Winner), and **100% trilingual (`en`/`zh-Hans`/`ja`) `Localizable.xcstrings`** covering 4,695 catalog entries and all 3,051 static `OrbitL10n` calls.
- **Shared `OrbitAppleKit` Parity Layer & Expanded Desktop UniFFI (`crates/orbit-ffi-uniffi`)**: added `desktop-ffi` exports for Git stash/conflicts/PR/LSP/FIM/CDP/account slots/plugins/session ops with synchronized Swift & Kotlin bindings, extracted 7 shared logic modules (`OrbitFuzzyMatcher`, `OrbitShortcutRegistryLogic`, `OrbitNotificationPolicyLogic`, `OrbitSettingsDomainModels`, `OrbitStageParityLogic`, `OrbitComposerShelvesLogic`, `OrbitWorkbenchParityLogic`) plus `OrbitQRCodeView` and `OrbitSyntaxHighlightRenderer` into `OrbitAppleKit` for macOS & iOS reuse ([#337](https://github.com/danielgaoyy/orbit/pull/337)).

### Fixed
- **Antigravity Credential Expiry Detection & Security Hardening**: improved Antigravity unauthenticated/revoked credential detection in `orbit-daemon` and `orbit-providers`, and resolved 97 adversarial review findings across SVG/MathML fail-closed sanitization, sandboxed `WKWebView` & MCP bridge isolation, `0o600` atomic private exports, Relay `?ft=` token redaction, `file:` URL guards, voice safety checks, and 120Hz hot-path caching ([#337](https://github.com/danielgaoyy/orbit/pull/337)).

---

## [0.15.47] - 2026-12-18

### Added
- **Flagship Native macOS 14+ Desktop Client (`apps/macos`) & Dual-Track macOS Release**: introduced Orbit's Apple Silicon native AppKit/SwiftUI desktop client (`Orbit-macOS-Native-AppleSilicon.dmg`, `dev.orbit.desktop.beta`, isolated `~/.orbit/macos-client.sqlite` read-only seeded from `desktop-client.sqlite`) published in parallel alongside the existing Tauri v2 macOS release (`Orbit-macOS-AppleSilicon.dmg`, `dev.orbit.desktop`, macOS 11+); includes Raycast-inspired translucent `NSSplitViewItem` chrome, 120Hz CoreText `OrbitStageDocumentView` (`0.31ms`/`0.44ms` scroll p50/p95, `0.00pt` prepend drift, cross-block selection & `NSTextFinderClient`), native `OmniComposer` with `/` & `@` autocomplete, Outline Jump Rail, `AVKit`/`PDFKit`/Lightbox media previews, full 12-tab Workbench (`orbit term-relay` + `GhosttyKit` bridge + floating detached terminal reparenting, TextKit 2 ETag/LSP/FIM editor, Unified/Side-by-Side Git Review/Stash/Conflicts/PR Patrol, sandboxed `WKWebView`), `⌃⌥Space` global Quick Dispatch panel, MenuBar HUD, interactive notifications, Sparkle 2 Beta updates, and 16-section native `⌘,` Settings ([#334](https://github.com/danielgaoyy/orbit/pull/334)).
- **Shared `OrbitAppleKit` SwiftPM Package & iPhone Duo Foldable Support**: extracted shared Apple logic, CoreGraphics avatar/provider icon rasterizers, `OrbitL10n`, `OrbitCoreExecutor`, and `@Observable` domain stores into `apps/apple/Packages/OrbitAppleKit`; raised `apps/ios` baseline to iOS 17.0 and added 2D viewport classification (`.compactPortrait`, `.compactLandscape`, `.duoBook`, `.duoTabletop`, `.expanded`), software-keyboard tabletop crease lift, Sheet↔Inline inspector continuity, Apple Pencil Scribble (`UIScribbleInteraction`), and shared `.orbitHoverHighlight` ([#334](https://github.com/danielgaoyy/orbit/pull/334)).
- **Bridge Tauri macOS 14+ & Apple Team-ID Updater Gate**: added pre-swap and atomic-script `LSMinimumSystemVersion` (`os_version >= 14.0`) and Apple Developer `TeamIdentifier` verification to `apps/desktop/src-tauri/src/updater.rs` so macOS 11–13 machines cleanly refuse macOS 14+ native DMGs ([#334](https://github.com/danielgaoyy/orbit/pull/334)).

### Changed
- **Retired Legacy Web PWA & WASM Client (`apps/web`, `crates/orbit-client-wasm`)**: removed the browser PWA and WASM client crate while preserving `orbit daemon --serve-web` as a generic static asset host; froze `apps/desktop` (Tauri v2) to Windows/Linux maintenance plus dual-track macOS compatibility ([#334](https://github.com/danielgaoyy/orbit/pull/334)).

---

## [0.15.46] - 2026-12-18

### Added
- **Multi-Account Visibility, Per-Session Account Selection & Scoped Default Switching**: unified the Composer quota pill and account switcher into a single interactive footer entry displaying the active account slot's weekly remaining quota and popover controls to switch accounts mid-conversation or pick an explicit account slot for new draft conversations (`account_slot_id` wired across `CreateAgent`, Tauri IPC, UniFFI, HarmonyOS N-API, and WASM); added `RenameAccountSlot`, scoped default-account migration (`AccountSwitchMigrationScope`), cross-slot credential deduplication, and atomic slot-deletion cleanup across daemon, store, Desktop, and HarmonyOS ([#330](https://github.com/danielgaoyy/orbit/pull/330)).

### Changed
- **Stage Account-Switch Hairline Divider & Middle-Truncated File Paths**: rendered mid-conversation account-switch and credential-reload notices using the unified `TimelineSeparatorRow` hairline divider shared with context compaction (supporting both current dashless notices and legacy `─── ... ───` records), and introduced responsive middle-ellipsis file path truncation (`MiddleTruncatedPath`, aligned with HarmonyOS `EllipsisMode.CENTER`) in Desktop step rows and single-file change pills so filenames and extensions remain visible ([#331](https://github.com/danielgaoyy/orbit/pull/331)).

### Fixed
- **Side Question (`/btw`) Isolated Account-Slot Auth & Weekly Quota Readout**: aligned `/btw` side sessions with the owning main conversation's active account slot and sandbox environment (preventing `Authentication required` failures when using isolated Antigravity/Codex/Claude slots), hardened `orbit-shim` account-slot sandbox isolation, and anchored the Composer footer quota readout strictly to the active model pool's weekly window instead of taking the minimum across 5-hour and weekly buckets ([#330](https://github.com/danielgaoyy/orbit/pull/330)).
- **Default New Conversations to Local & Guard Auto-Clustering Against Worktrees**: blocked daemon Auto-Clustering from silently routing local (`worktree = false`) conversations into isolated `is_worktree = true` workspaces, aligned Desktop's default `draftUseWorktree` preference to `false` (matching daemon and mobile clients), and isolated Composer Hero Header Local/Worktree picks into a per-draft `draftUseWorktreeOverride` that resets after submission without mutating global Settings ([#331](https://github.com/danielgaoyy/orbit/pull/331)).

---

## [0.15.45] - 2026-12-18

### Fixed
- **Mobile Session Open Scroll-to-Bottom & Missing Jump-to-Bottom Button (iOS & Android)**: isolated `StageScrollAnchorController` ownership across SwiftUI `.id(sessionKey)` view replacements with monotonic per-instance owner tokens (`OrbitStageScrollOwnershipLogic`) and session-scoped `StageScrollViewBridge` attachment so outgoing `.onDisappear` teardown can no longer wipe `onNearBottomChanged` / `onUserScrolledUp` / `onContentHeightChanged` callbacks or cancel incoming initial bottom seeks; queued deferred `pendingBottomSeek` whenever `startJumpToBottom` runs before `UIScrollView` attaches so newly opened sessions immediately converge to the latest message and `StageJumpToBottomButton` reliably appears whenever scrolled up; updated Android `StreamStageScreen` to track `pendingInitialBottomScroll` + `hasStageRows` so remote sessions whose `latestSeq` arrives ahead of `TimelineCatchup` turns still land flush at the bottom ([#328](https://github.com/danielgaoyy/orbit/pull/328)).

---

## [0.15.44] - 2026-12-17

### Fixed
- **Unrestricted Read-Only File & Media Viewing for Master Sessions**: removed the artificial workspace containment allowlist, timeline reference scraping (`orbit-store::temp_refs`), and sensitive-filename denylist from `ReadWorkspaceFile`, `ReadMediaRange`, `ReadMediaPreview`, and local `orbit-client-core` direct reads so authenticated Master sessions can inspect any existing regular file accessible to the host OS user (including account-slot artifacts, dotfiles, logs, and symlinks) without spurious `Access denied: ... is outside the workspace directory` errors; preserved strict `MasterOnly` RPC gating, `writable = false` and workspace-confined write/create/rename/delete guards, deleted-worktree fallback to `cwd`, regular-file validation, 4 KiB magic-byte sniffing on media endpoints, and workspace-scoped external OS open validation ([#326](https://github.com/danielgaoyy/orbit/pull/326)).

---

## [0.15.43] - 2026-12-17

### Fixed
- **Account-Slot Artifact & Media Previews with Credential Isolation**: share a single account-slot artifact and sensitive-path policy in `orbit-store` across daemon and local client previews so agent artifacts inside isolated provider account slots (`.gemini/antigravity-cli/brain`, `.gemini/antigravity/brain`, `.claude/projects`, `.claude/plans`) resolve and stream cleanly without `Access denied`, while continuing to block all slot credentials, tokens, `.git` directories (case-insensitive), and leaf symlinks; added daemon fallback in `orbit-client-core` media server for `--home` local sessions and raw-filename prefiltering for non-JSON `artifact_revisions` and `side_question_entries` ([#324](https://github.com/danielgaoyy/orbit/pull/324)).
- **Unified Native Save As Sheet & Download Pipeline**: replaced the external `osascript` dialog on macOS with an in-window native `NSSavePanel` sheet and unified Desktop/Web file downloads, exports, diagrams, artifacts, and media previews through `save_local_file` IPC with `~/Downloads` start-directory resolution and atomic file writes ([#323](https://github.com/danielgaoyy/orbit/pull/323)).

---

## [0.15.42] - 2026-12-17

### Fixed
- **Preserve Codex Native Mid-Turn Steer Placement Across Cold Reattach**: persisted Codex's provider-assigned `provider_turn_id` in `turn_lifecycle` (`DriverEvent::NativeTurnBound`) and hydrated `native_turn_id` on cold reattach so steering a running Codex session after an `orbit daemon` hot-restart immediately dispatches native `turn/steer` instead of silently deferring behind the active turn (which previously caused new replies and tool updates to render above the user's steer bubble while leaving the spinner stuck below it); added rolling-upgrade recovery from live `params.turnId` notifications/requests and on-demand `thread/turns/list` (`itemsView: "notLoaded"`) probing to promote reattached steers/interrupts immediately and clear `driver_deferred_prompts`, and buffered single-message mid-turn `PromptDeliveryUpdated` events behind unfinalized steer prompts so `UserPrompt.seq < AgentMessageDeliveryUpdated.seq` across tail pagination ([#321](https://github.com/danielgaoyy/orbit/pull/321)).

---

## [0.15.41] - 2026-12-17

### Fixed
- **Automatic Client-Side Remote Loopback OAuth Callback Relay (Hermes & Claude Code)**: when signing in to loopback PKCE OAuth flows on a remote Orbit host (such as Hermes `google-ai-ultra`, `openrouter` OAuth, `openai-codex` browser flow, or Claude Code), `orbit-client-core` now forces `remote_mode = true` and synchronously binds a short-lived local loopback listener (`127.0.0.1` + best-effort `[::1]` for `localhost`) before the UI opens the browser, forwarding the callback over Orbit's Noise E2EE session via `SubmitAccountSlotLoginCode` (compatible with `v0.15.40` daemons) and returning a hardened completion page instead of `ERR_CONNECTION_REFUSED` ([#318](https://github.com/danielgaoyy/orbit/pull/318)).
- **Daemon Loopback Relay Parity & Web Fallback UX**: extended daemon loopback callback capture/relay to `ClaudeCode` with IPv6 `[::1]` local delivery fallback, applied piped-stdin `getpass` wrapping across all Hermes `pipe_stdin` flows (fixing OpenRouter headless code prompts under SSH), fixed `AccountLoginDialog`'s `isLocalHost` fallback default, and added localized (`en` / `zh-CN` / `ja`) manual-paste guidance before opening the browser when no local loopback listener can bind (e.g. Web or port collision) ([#318](https://github.com/danielgaoyy/orbit/pull/318)).

---

## [0.15.40] - 2026-12-17

### Added
- **Automatic Fleet Mesh Migration & Expansion Token Reuse**: when a Fleet Mesh changes or expands to include additional machines, `IssueMeshToken` reuses active peer tokens idempotently on unchanged or expanded allowlists (rotating strictly on shrink/TTL tighten), `MigrateMeshScope` + persistent pending migrations seamlessly move existing agents, workspaces, and schedules onto the latest active `mesh_id`, human prompts on master sessions adopt the active mesh scope, peer auth errors fail fast instead of masking behind SSH fallback, and `orbit-client-core` self-heals stale mesh token auth failures automatically ([#316](https://github.com/danielgaoyy/orbit/pull/316)).
- **Host-Wide Global Account Switch Propagation & Goal Auto-Resume**: switching a provider's active default account (`SetDefaultAccountSlot`) or re-logging in externally via CLI (`agy login`, `codex login`, `claude auth login`) now propagates across all same-provider sessions on the host — immediately switching idle, errored, quota-blocked, and auto-paused `/goal` sessions (replaying blocked prompts and auto-resuming non-user-paused goals), deferring cleanly until turn settle for healthy running turns (or switching immediately if quota exhausts mid-turn), and silently aligning cold historical threads without bumping `updated_at` ([#316](https://github.com/danielgaoyy/orbit/pull/316)).

### Fixed
- **External Relogin Propagation, Stale Failover Candidates & Quota Pill Color**: route filesystem auth watcher updates through shared `handle_external_default_auth_change` so external CLI re-logins propagate even headless; clear stale `Exhausted`/`cooldown_until` on `"default"` and isolated slots when live quotas recover (`> 5%`); dynamically reconcile active `ConversationFailoverState` candidates and status on quota refreshes, logins, and slot deletions; derive `ComposerQuotaPill` color strictly from displayed remaining percentage so healthy balance (e.g. `78%`) is never painted danger red; and synthesize ready fallback candidates / host-default switch targets in `QuotaFailoverStrip` and `ComposerAccountPicker` ([#316](https://github.com/danielgaoyy/orbit/pull/316)).

---

## [0.15.39] - 2026-12-16

### Added
- **Zero-Hardcoding Dynamic Hermes Auth Discovery & Official Plugin Auto-Install**: dynamically introspect every supported Hermes login provider via Hermes's `--print-runtime-command` boundary (built-in providers, installed model-provider plugins, configured custom endpoints aligned with Hermes `credential_pool.py` pool keys, and uninstalled official catalog plugins such as `google` → **Google AI Ultra** OAuth and **Gemini** API key, while automatically skipping discontinued flows like `qwen-oauth`), broadcast them via backward-compatible `ProviderMultiAccountCapability.login_methods` across Rust, Desktop, and HarmonyOS, auto-install/enable required official plugins on click, and group OAuth / Custom endpoints / API Key providers with inline search in Desktop UI ([#314](https://github.com/danielgaoyy/orbit/pull/314)).
- **Generic Secret-Safe Hermes OAuth & Remote Loopback Callback Relay**: handle all Hermes device-code, loopback PKCE, and manual-code PKCE OAuth flows cleanly (including SSRF-validated remote `127.0.0.1`/`localhost` callback URL relay pinned to the session's own `(host, port, path)` and duplicate-browser suppression) ([#314](https://github.com/danielgaoyy/orbit/pull/314)).

### Changed
- **Fast, Concurrent, Scoped CLI Harness Updates**: add `hermes update --check` preflight (reducing up-to-date Hermes checks from ~45–135s to ~2–3s while failing fast on unreachable release channels), scope `--version` probing and post-update model catalog refreshes to targeted harnesses, replace the daemon-wide serial update lock with per-target and per-package-manager locks for parallel self-updates, and dispatch per-CLI concurrent updates in Desktop **Settings → Agents** with live status and elapsed duration feedback ([#314](https://github.com/danielgaoyy/orbit/pull/314)).

### Fixed
- **Hermes API-Key Stdin Delivery & Cold-Cache Credential Visibility**: override Python's `getpass.getpass()` over piped `stdin` so Hermes API-key logins never hang or exit under `/dev/tty` / `process_group(0)` / Windows console buffers, recover flushed `stdout` from `hermes --version` when its passive update check times out, warm detected accounts at daemon startup, and subscribe `ComposerModelPicker` and `HostUsageSection` reactively to `account_slots` and `account_capabilities` ([#314](https://github.com/danielgaoyy/orbit/pull/314)).

---

## [0.15.38] - 2026-12-16

### Changed
- **Orbit Cloud Sync (Cloudflare Workers + D1) with 1-Click GitHub & Google OAuth**: replaced GitHub Secret Gist / Personal Access Token Cloud Sync with a self-hostable Cloudflare Workers + D1 backend (`services/cloud-sync-worker/`) and 1-click browser sign-in for both **GitHub** (`read:user`, upstream token revoked immediately) and **Google** (`openid email profile` with PKCE `S256`), minting per-device 365-day sliding sessions with unlimited devices across Desktop, iOS, Android, HarmonyOS, and `orbit login` / `orbit sync` CLI while preserving full client-side zero-knowledge AES-256-GCM E2EE vaults, Instant Unlock, optional Manual Passphrase, and `orbit://sync-login?v=2&p=...` Device Links ([#311](https://github.com/danielgaoyy/orbit/pull/311)).

### Fixed
- **Permanent Fix for Repeated Cloud Sync `401: Bad credentials` Logouts**: eliminated GitHub OAuth App's 10-token-per-user eviction limit across multi-host fleets and mobile clients so devices stay signed in across months without unexpected re-authentication prompts ([#311](https://github.com/danielgaoyy/orbit/pull/311)).

---

## [0.15.37] - 2026-12-16

### Added
- **Hermes Account & Credential Switching**: inspect pooled Hermes credentials (`hermes auth list`), switch the active credential (`hermes auth priority <pool> <id> 0`), remove or log out credentials (`hermes auth remove` / `logout`), and add OAuth or API key sign-ins directly from **Settings → Usage & Accounts** or inline inside the conversation model picker ([#310](https://github.com/danielgaoyy/orbit/pull/310)).

### Changed
- **Simplified Desktop Settings & Hermes Model Picker**: removed the 35-agent ACP Registry wall (`HostAcpSection`) and `"ACP Agents"` jargon from Desktop UI (preserving backend/CLI compatibility), promoted Hermes as a first-class engine alongside Claude Code / Codex / Antigravity, reordered **Settings → Agents** around Installed Engines and Personal Agent, widened the Hermes model picker (`304px`), stripped verbose `"ChatGPT or Codex Subscription · "` prefixes into clean model names with provider filter pills and badges, and enabled direct Hermes model selection on new draft sessions ([#310](https://github.com/danielgaoyy/orbit/pull/310)).

### Fixed
- **Stale Hermes Runtime Recovery & Control Error Deduplication**: preserve JSON-RPC `error.data.details` in `orbit-providers` and `orbit-shim`, suppress duplicate timeline warning banners when an interactive caller is already waiting on the RPC, deduplicate and auto-clear local `set_config_failed` notices on subsequent `Ack`, and automatically recycle verified-idle Hermes shims on recoverable stale-runtime `session/set_model` failures or after `acp:hermes` CLI upgrades ([#310](https://github.com/danielgaoyy/orbit/pull/310)).

---

## [0.15.36] - 2026-12-16

### Fixed
- **Suppress Inter-Agent Peer Chatter on Primary Conversation Stages**: stop rendering `peer_message` envelopes and follow-up direct messages from non-router agents as right-aligned user prompt bubbles or outline jump entries on primary user-facing conversation stages across Desktop, Web WASM, iOS, Android, and HarmonyOS, while preserving delegated prompt bubbles on subagent/automation sessions, `initial_prompt`, `workspace_broadcast`, external triggers, Personal Router directives, permission requests, and failed finish alerts ([#306](https://github.com/danielgaoyy/orbit/pull/306)).

### Changed
- Skip loading unused host Git diffs on composer prompt sends that do not need review context, and consolidate prompt delivery and Fleet sidebar project grouping / conversation ordering inside `orbit-client-core` ([#305](https://github.com/danielgaoyy/orbit/pull/305), [#307](https://github.com/danielgaoyy/orbit/pull/307)).

---

## [0.15.35] - 2026-12-16

### Added
- Update an installed Hermes CLI alongside other agents in Settings → Agents or with `orbit harness update`. Use `orbit harness update hermes` to update Hermes alone ([#302](https://github.com/danielgaoyy/orbit/pull/302)).
- Sign in to Hermes from Personal Agent settings or the conversation model picker. Choose ChatGPT/Codex or Nous Portal in a browser, or enter an OpenRouter, OpenAI, Anthropic or DeepSeek API key. Choose a model to switch providers in an idle session ([#302](https://github.com/danielgaoyy/orbit/pull/302)).
- When an Orbit upgrade is available, use the top-right arrow to update this computer. With multiple hosts, the menu also offers a fleet update that upgrades reachable remote hosts before relaunching Desktop ([#302](https://github.com/danielgaoyy/orbit/pull/302)).

### Fixed
- Recover subagent history across pages, reconnects and hosts, and keep completed interactive subagents visible in Overview ([#298](https://github.com/danielgaoyy/orbit/pull/298), [#300](https://github.com/danielgaoyy/orbit/pull/300)).
- Restore Web conversation history after a remote rewind ([#301](https://github.com/danielgaoyy/orbit/pull/301)).

---

## [0.15.34] - 2026-12-16

*(Supersedes unpublished `v0.15.30`–`v0.15.33` tags after `windows-release-smoke` Phase 2 caught ~21 sequential Windows PowerShell 5.1 ACL cold starts and a blocking shutdown-future ACL call exceeding the 8-second Windows daemon health-check window.)*

### Fixed
- **Batched Windows Private ACL Hardening & Fast Daemon Startup**: extended `crates/orbit-shim/src/private_acl.ps1` with strict Windows PowerShell 5.1 JSON-array stdin batching (`ORBIT_ACL_PATHS_B64=stdin`, mutually exclusive with `ORBIT_ACL_PATH`, strict UTF-8 & Boolean `dir` validation, exact `PathBuf` deduplication, and 128-entry chunking) via shared `orbit_shim::harden_private_paths` and `orbit_client_core::windows_acl::restrict_paths`; updated `DaemonRuntime::bootstrap`, `OrbitStore::open` (preserving parent-before-create ACL ordering and unconditional post-open sidecar hardening), `secure_identity`, and `service_resources` (level-by-level BFS) to cut ~21 sequential `powershell.exe` cold starts down to ~2 batched invocations; eliminated the blocking `secure_identity` call inside `axum::serve`'s graceful-shutdown future; added exclusive `hard_link` initial publication for `host-keypair.json` and `mcp-token`; preserved atomic `0700` Unix directory creation; normalized `.local\bin\orbit.exe` path separators and raised the Windows `install_supervised` health-check timeout from 8s to 20s; added live Windows PowerShell 5.1 batch, permissive-parent/sidecar SQLite, concurrent bootstrap, `umask 0000` Unix, and timed daemon `/healthz` regression tests ([#296](https://github.com/danielgaoyy/orbit/pull/296)).

---

## [0.15.33] - 2026-12-16

*(Supersedes unpublished `v0.15.30`–`v0.15.32` tags after `windows-release-smoke` Phase 2 caught Windows reporting renamed backup filenames for live pre-upgrade `orbit.exe` processes during `orbit daemon up` handoff.)*

### Fixed
- **Windows Retired-Image Process Identity Verification**: added a strict shared matcher (`orbit_shim::matches_windows_executable_name`) recognizing `<name>.exe` and (strictly for `orbit`) Orbit's exact rename-aside backup filenames (`orbit.exe.nsisbackup.<pid>.<ticks>[.bak]`, `orbit.exe.txbackup.<24hex>`, `orbit.exe.old[.<pid>[.<8hex>]]`) reported by Windows after an in-place NTFS upgrade renames a live running `orbit.exe`; wired into `orbit-cli` (`discover`, `matches_command`, `verify_listener`, `stop_verified`) and `orbit-shim` (`matches_shim_command`, `verified_shim`) so both `orbit daemon up` upgrade handoff and surviving detached shims stay verified without weakening spoofed-binary checks; added live Windows NTFS rename-while-running regression coverage ([#293](https://github.com/danielgaoyy/orbit/pull/293)).

---

## [0.15.32] - 2026-12-16

*(Supersedes unpublished `v0.15.30` and `v0.15.31` tags after `windows-release-smoke` Phase 2 caught the Windows PowerShell 5.1 `PSModulePath` inheritance failure when `orbit` runs under PowerShell 7.)*

### Fixed
- **Windows PowerShell 5.1 `PSModulePath` Isolation**: isolated all internal Windows PowerShell 5.1 (`%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`) system invocations (`orbit-shim` private ACLs, `orbit-client-core` `windows_acl::powershell5_command()`, `orbit-cli` Windows lifecycle/service/machine ACLs, `orbit-relay` ACLs, `orbit-daemon` Windows SAPI TTS with single validated absolute system root, and Desktop updater/`shell_prefs`) from inherited PowerShell 7 (`pwsh.exe`) `PSModulePath` entries that previously broke `Get-Acl` / `Microsoft.PowerShell.Security` auto-loading with `CouldNotAutoloadMatchingModule`; preserved and restored the parent's original `PSModulePath` (present or absent) when the Desktop update coordinator relaunches `orbit-desktop.exe` or invokes `orbit daemon up`; stripped inherited `PSModulePath` on Windows PowerShell 5.1 launches across PTY/stdio shims, provider `.ps1`/direct PS5/side-session/ACP terminal commands, daemon hot-restart, hooks, and external terminal fallbacks while preserving `pwsh.exe` and explicit env overrides; added live Windows poisoned-`PSModulePath` regression tests with module-loading negative controls and comment-stripped function-scoped static guardrails in `scripts/check-windows-guards.mjs` ([#291](https://github.com/danielgaoyy/orbit/pull/291)).

---

## [0.15.31] - 2026-12-16

*(Supersedes unpublished `v0.15.30` tag after the `windows-release-smoke` gate caught the headless Windows ConPTY startup DSR stall below.)*

### Fixed
- **Headless Windows ConPTY Startup DSR Unblocking**: added a split-invariant `InitialConPtyDsrFilter` and two-lane `PtyWriteQueue` with bounded startup write gating in `orbit-shim` so Windows ConPTY's initial `\x1b[6n` DSR query is answered immediately (`\x1b[1;1R`) without waiting for an attached `xterm.js` frontend (unblocking `orbit terminal create/send-keys/capture`, MCP terminal tools, and background scripts) while stripping only that single startup probe and preserving all subsequent interactive TUI `\x1b[6n` queries; hardened `windows-release-smoke.ps1` with fail-closed JSON capture parsing and autonomous Phase 2 verification ([#287](https://github.com/danielgaoyy/orbit/pull/287)).
- Kept `/btw` side follow-ups synchronized with current sessions, separated draft history from unavailable sessions, and preserved original session ownership for side answers and restored Desktop tabs ([#285](https://github.com/danielgaoyy/orbit/pull/285), [#288](https://github.com/danielgaoyy/orbit/pull/288)).

---

## [0.15.30] - 2026-12-16

### Added
- **Full Windows vs. macOS Desktop, Daemon, Installer & CLI Parity** across all 85 audited parity areas ([#274](https://github.com/danielgaoyy/orbit/pull/274)):
  - **Seamless Zero-Downtime Windows Updates & Installers**: eliminated `Error opening file for writing: ...\Orbit\orbit.exe` during in-place upgrades by introducing `NSIS_HOOK_PREINSTALL` / `POSTINSTALL` / `PREUNINSTALL` atomic sidecar rename-out with transaction rollback & fail-closed uninstall cleanup, `orbit daemon windows-lifecycle` (`status` / `migrate` / `uninstall-cleanup`) with normalized verbatim/nested/apostrophe SCM & Scheduled Task discovery, native silent/passive NSIS & MSI self-updates (`updater.rs`) that keep detached `orbit shim` sessions alive across daemon restarts, atomic macOS DMG rollback on failed mount/copy, custom `deploy/install.ps1` + user/machine runtime staging, and authentic Windows Authenticode signing (`scripts/windows-sign.ps1`) + live N-1 -> N release smoke (`windows-release-smoke.ps1`).
  - **Windows Daemon, NTFS ACL, Sandbox & Provider Hardening**: authenticated `POST /api/daemon/shutdown` over Named Pipes & loopback with listener PID/timestamp verification and legacy HTTP 404 compatibility, owner-verified private NTFS ACLs on auth secrets / relay config / account slots / machine runtime, unconditional Windows sandbox credential scrubbing across stdio/PTY/login/cached shell env with mode-specific provider credential restoration and home-scoped sandbox scratch storage, native OAuth URL interception (removing `.cmd` batch wrappers), npm `.cmd` shim unwrapping for multiline prompts across Claude/Codex/Pi/ACP/side-sessions, Windows `/btw` account-slot isolation (`WarmSideLaunchConfig.env`), and Common Controls v6 manifest embedding across all Windows Tauri targets.
  - **Windows Desktop UX, Shortcuts, xterm & Multi-Host Parity**: eliminated macOS modifier glyphs (`⌘`/`⌥`/`⇧`/`⌃`/`⌫`) on Windows, added `AltGr`/dead-key/IME-safe shortcut guards (`Ctrl+Alt+O`, `Ctrl+Alt+D`, `Ctrl+P`, `F11`), platform-aware reserved shortcut validation and atomic Quick Open swap, native Windows scrollbars, WinRT toast AUMID registration, single-instance deep-link forwarding, native clipboard image paste with ownership generations, acknowledged detached terminal reattachment (`ack_terminal_reattach`) with fail-closed xterm binary stream gating and authoritative host-home resolution (`resolve_host_home_dir`), structured trilingual (`en`/`zh-CN`/`ja`) CLI PATH install feedback, and full Windows CI (`windows-latest` workspace + Tauri + Node + unsigned NSIS/MSI packaging) and documentation parity.

### Fixed
- Repaired HarmonyOS notification preferences host scoping, gateway preservation, schedule/peer confirmation drafts, Cloud Sync / workflow / monitor requests, voice dictation, and file preview regressions ([#282](https://github.com/danielgaoyy/orbit/pull/282)).

### Changed
- Modularized the Pi RPC driver with unified prompt queueing ([#283](https://github.com/danielgaoyy/orbit/pull/283)) and organized `/btw` side workers while reducing tool-step memory retention ([#284](https://github.com/danielgaoyy/orbit/pull/284)).

---

## [0.15.29] - 2026-12-15

### Added
- Made reactive async subagent wakeup the default orchestration experience and added anti-polling guards across Orbit MCP: Antigravity sessions with Orbit MCP enabled now receive a compact static `<orbit_mcp_orchestration>` directive via `_meta.antigravity.systemPrompt.append`, async dispatch tools (`create_agent`, `send_agent_prompt`, `spawn_workspace_peer`, `message_peer`, `fork_agent`) and wait timeouts return honest `notify_on_finish` and host/mesh-aware `next_step` guidance, and active inspection tools (`get_agent_status`, `get_agent_activity`, `read_peer_context`, `list_agents`, `workspace_peers`) track consecutive active polls and escalate with `polling_detected: true` (`poll_count >= 2`) while excluding `/btw` read-only side tokens ([#277](https://github.com/danielgaoyy/orbit/pull/277)).

### Changed
- Modularized the Codex app-server driver into cohesive submodules ([#280](https://github.com/danielgaoyy/orbit/pull/280)).

---

## [0.15.28] - 2026-12-15

### Added
- Ultra-fast remote image & video preview and streaming over standard zero-knowledge E2EE Relay with zero user setup and full backward compatibility: split `SecureChannel` onto lock-free full-duplex `SecureSender`/`SecureReceiver` (`StatelessTransportState`), raised SSH Relay flow-control window to `16 MiB`, added `HostInfo::supports_media_preview` / `ReadMediaPreview` (`ImageThumbnail`, `VideoPoster`, `VideoFastStream`) / `CancelMediaStream` / `orbit-media-lane`, added short-TTL daemon media authorization caching + pure-Rust EXIF-aware image downscaling (`image`, zero C deps) + pure-Rust MP4 layout inspection + opportunistic `ffmpeg` video poster and `+faststart`/720p proxy caching (32 MiB RAM + 512 MiB `0600` disk LRU) behind a 3-tier biased priority writer (`Wire`/`Terminal` > fast media > bulk media), upgraded `orbit-client-core` with a lazy 2-lane dedicated Relay E2EE media tunnel pool, `256 KiB` 10-way pipelined single-flight streaming, 96 MiB RAM + 512 MiB persistent file & chunk disk LRU cache, MP4 tail `moov` speculative prefetch, RAII stream cancellation, and HTTP/1.1 Keep-Alive, and delivered progressive instant-preview → full-res lightbox upgrades, click-to-play video poster cards, and a `Fast` / `Original` playback toggle across Desktop (`en`/`zh-CN`/`ja`), iOS, Android, and HarmonyOS ([#275](https://github.com/danielgaoyy/orbit/pull/275)).

### Fixed
- Fixed HarmonyOS composer model picker live UI refresh, layout alignment, ACP/`/btw` parity, and concurrent selection race guards ([#278](https://github.com/danielgaoyy/orbit/pull/278)).

### Changed
- Modularized the Claude Code driver, daemon shim reattachment & turn recovery, driver event persistence/shutdown, and frontend Chrome smoke lifecycle with offline PWA verification ([#271](https://github.com/danielgaoyy/orbit/pull/271), [#272](https://github.com/danielgaoyy/orbit/pull/272), [#273](https://github.com/danielgaoyy/orbit/pull/273), [#276](https://github.com/danielgaoyy/orbit/pull/276)).

---

## [0.15.27] - 2026-12-15

### Fixed
- Hardened Hermes & ACP child-process stability and prevented permanent port `6868` drift: ACP/provider spawns now await warm login-shell env on cold daemon start, inherit active OS system proxies (macOS `scutil --proxy`, Windows `reg query`, Linux `gsettings`, preferring HTTP(S) over SOCKS on mixed ports and rejecting embedded credentials) while always merging loopback exclusions (`127.0.0.1,localhost,::1,*.localhost`) into `NO_PROXY`/`no_proxy` so local Orbit MCP never routes through outbound proxies; ACP model probes now use per-agent single-flight locking, longer startup/probe budgets, and graceful `stdin EOF -> PGID SIGTERM -> SIGKILL` teardown (skipping redundant background `hermes` probes while a live router session is initializing/running); and `orbit daemon` briefly retries `AddrInUse` on restart and only persists an isolated fallback port when another Orbit daemon owns the port ([#269](https://github.com/danielgaoyy/orbit/pull/269)).
- Fixed Composer Footer telemetry accuracy, TPS inflation, ledger turn/step accounting, and multi-pool quota pill scoping: replaced mismatched billable-output/streaming-time TPS division with strictly scope-matched live streaming `(timed_stream_tokens, active_generation_ms)` (hiding `tok/s` when no reliable streaming segment exists), eliminated sliding-window first-sample bias and zero-duration live overlay inflation, prevented duplicate finalized text (`delta == 0`) from prematurely truncating active tool durations, added additive SQLite `usage_ledger` columns (`timed_output_tokens`, `entry_kind`, `turn_id`) for primary-only turn counts and atomic `(agent_id, turn_id)` deduplication (preserving preempted turn attribution) with linearizable `usage_write_rev` cache guards, emitted authoritative provider `inference_steps` and `last_call_prompt_tokens` with live/settled cost parity and Gemini 4 / GPT-6 pricing entries, scoped `ComposerQuotaPill` to the active `(provider, model)` quota pool so unrelated exhausted pools never show false `0%` alerts, and shortened `ContextOccupancyPill` initial session-switch load delay (`1200ms -> 150ms`) ([#269](https://github.com/danielgaoyy/orbit/pull/269)).
- Hardened daemon finish notifications, shim prompt attribution, UTF-8 Claude model-suffix parsing, bounded Hermes fleet version discovery, and atomic client replica cursor commits ([#264](https://github.com/danielgaoyy/orbit/pull/264), [#265](https://github.com/danielgaoyy/orbit/pull/265), [#266](https://github.com/danielgaoyy/orbit/pull/266), [#267](https://github.com/danielgaoyy/orbit/pull/267)).

### Changed
- Modularized high-churn daemon, provider, and client-core subsystems (media server, Stage cache & pagination, Git review, finish subscriptions, prompt delivery/recovery, and Claude/Codex usage tracking) to improve maintainability and hot-path performance ([#264](https://github.com/danielgaoyy/orbit/pull/264), [#265](https://github.com/danielgaoyy/orbit/pull/265), [#266](https://github.com/danielgaoyy/orbit/pull/266), [#267](https://github.com/danielgaoyy/orbit/pull/267)).

---

## [0.15.26] - 2026-12-15

### Fixed
- Aligned `ComposerPlanShelf` / `SessionPlanShelf` lifecycle across Desktop, iOS, and HarmonyOS with Antigravity's per-request `update_steps` checklist: retire any previous-turn plan immediately on the next turn (whether settled or unfinished), remove synthetic `(paused)` / `(已暂停)` labels in favor of calm static unfinished rows, auto-collapse unfinished plans on turn stop, and keep cold-opened historical stopped sessions clean ([#262](https://github.com/danielgaoyy/orbit/pull/262)).
- Eliminated iOS `timer waiting` / `subagent running` activity wave jumping: replaced `.repeatForever` SwiftUI animations in `OrbitStatusPulseModifier`, `OrbitPulsingSymbolView`, and `PulsingDotView` with `TimelineView`-driven cosine opacity (preventing `LazyVStack` layout capture), made automatic bottom-follow compensation non-animated with generation-owned retries and valid tail detection, fixed pre-iOS 18 scroll-interaction latching, unified equal-`latestSeq` agent card precedence between `activeAgent` and stage delta projection, and honored explicit zero autocomplete budgets ([#262](https://github.com/danielgaoyy/orbit/pull/262)).
- Preserved Desktop conversation scroll position when loading earlier history pages ([#261](https://github.com/danielgaoyy/orbit/pull/261)).

---

## [0.15.25] - 2026-12-14

### Fixed
- Fixed duplicate stale failure notifications and dropped completion reports when resuming an errored, closed, or archived subagent/peer via `send_agent_prompt`, `message_peer`, or `SendPrompt` RPC: persisted pre-prompt `min_settled_seq` baselines on `finish_subscriptions`, enqueued follow-up prompts before watching, unified baseline + torn-read terminal settlement guards across local/remote `FinishSubscriptionManager` and `wait_barrier`, switched finish watch timeline reads to tail-first (`200`), surfaced delivery dispatch failures immediately via `delivery_ack`, and disarmed `max_duration_secs` watchdogs once the initial turn settles cleanly ([#257](https://github.com/danielgaoyy/orbit/pull/257)).

---

## [0.15.24] - 2026-12-14

### Added
- High-performance inline image & video viewing across Stage conversations and Side Panel: added a 64 MiB chunk LRU cache, 15s remote metadata cache, and 4-way 1 MiB sliding-window pipelined `ReadMediaRange` fetcher in `media_server.rs` (with sandboxed SVG CSP and `data:` URI passthrough), HTML `<video><source>` / `<audio><source>` parsing, auto-promoted inline previews for local/workspace/`file://` Markdown media links, inline playable `PromptVideoPreview` for user-attached videos, expanded viewer sniffing (`SVG`, `AVIF`, `HEIC`, `TIFF`, `AVI`, `OGV`), and zero-Base64 loopback streaming in `FileViewerTab` ([#255](https://github.com/danielgaoyy/orbit/pull/255)).
- One-click native local file downloads (`save_media_file` → atomic streaming into the user's Downloads folder via local copy, 0-RTT cache hit, 4-way pipelined remote `ReadMediaRange`, `ReadWorkspaceFile` fallback, `data:` URI, or external HTTP stream, with `?download=1` fallback on Web) wired across inline media cards, `ImageLightbox`, `MediaPlayer`, `PdfViewer`, `PromptVideoPreview`, and Side Panel `FileViewerTab` with `en`/`zh-CN`/`ja` i18n parity ([#255](https://github.com/danielgaoyy/orbit/pull/255)).
- Added Classic Personal Access Token (`gist` scope) sign-in fallback in Desktop Settings → Cloud Sync with upfront fine-grained `github_pat_` and missing-scope rejection ([#255](https://github.com/danielgaoyy/orbit/pull/255)).

### Fixed
- Fixed orphaned `seq == 0` optimistic user prompt bubbles sticking permanently at the bottom of remote conversations after disconnects or outbox eviction by promoting unacknowledged prompts across reconnects and pruning them on `TimelineCatchup` (`!has_more`), subsequent committed `TimelineLive` `UserPrompt`, or outbox eviction ([#255](https://github.com/danielgaoyy/orbit/pull/255)).
- Overhauled GitHub Cloud Sync login reliability and rate-limit handling: check HTTP status & rate-limit headers (including `"abuse detection"` secondary limits) before JSON parsing across Device Flow and REST endpoints, persist verified tokens before Gist discovery to avoid burning GitHub's 10-token OAuth cap, clear stale `gist_id`/`last_etag` on account switch, sync Desktop/CLI tokens cleanly, raise ETag polling to 120s with conditional `If-None-Match` on clean `sync_now`, persist rate-limit backoff across restarts, and expose structured `last_error_kind` so rate limits display live countdowns instead of prompting re-authentication ([#255](https://github.com/danielgaoyy/orbit/pull/255)).

---

## [0.15.23] - 2026-12-14

### Fixed
- Fixed secondary Antigravity personal Google OAuth account sign-in, status verification, quota probing, fingerprinting, and isolated ACP sessions on `agy` 1.5+: added unified OAuth token resolution (`antigravity-oauth-token-unified` alongside legacy `antigravity-oauth-token`), forced cross-platform file-backed token storage (`AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`, allowlisted in Windows `orbit-shim` sandbox filtering), refreshed `antigravity-keyring-unavailable` mtime to prevent 1-hour keyring fallback, preserved Linux D-Bus Secret Service blocking on short-lived CLI commands, and avoided slow `/usage` stalls on explicitly revoked/expired credentials ([#252](https://github.com/danielgaoyy/orbit/pull/252)).

---

## [0.15.22] - 2026-12-14

### Changed
- Polished HarmonyOS NEXT mobile UX: consolidated header workspace tools into a native menu (`dot_grid_2x2`), suppressed cold-start compact side-panel overlays, refined Composer Gestalt and destructive action safeguards, removed sidebar conversation left-swipe actions while applying semantic warning color to long-press Archive, and aligned `/btw` Side Question overlays with full Main Stage & Composer parity (including `+` popover, Provider/Model/Thinking Effort slider, Fast Mode toggle, and live streaming) ([#250](https://github.com/danielgaoyy/orbit/pull/250)).
- Removed the floating top older-history loading capsule in HarmonyOS Stage views and eliminated scrolling/pagination jank across 90Hz real-device traces: fixed programmatic scroll-drift teleports during anchor restoration, added in-place boundary head-turn re-keying and stable `worked:<itemKey>` row keys, eliminated `@Trace` `ArrayProxy` storms on stage viewmodels, added a settled-item patch fast path, added a collapsed `StageStepGroupRow` fast path, deferred off-screen `FleetSidebar` updates while closed, and memoized `AdaptiveWorkspace` subagent summaries ([#250](https://github.com/danielgaoyy/orbit/pull/250)).

### Fixed
- Restored consistent vertical section spacing on the HarmonyOS Cloud Sync settings page ([#250](https://github.com/danielgaoyy/orbit/pull/250)).

---

## [0.15.21] - 2026-12-14

### Changed
- Modularized the HarmonyOS client architecture into clean DTO, helper, domain store, panel, settings, and stage modules with zero UI visual regressions, and migrated all HarmonyOS N-API RPCs to the pooled Tokio blocking executor with non-blocking `/btw` side questions ([#248](https://github.com/danielgaoyy/orbit/pull/248)).
- Optimized mobile performance, startup relay latency, and battery usage: Happy Eyeballs Direct-vs-Relay racing, shared `rustls` TLS 1.3 session resumption and IPv4/IPv6 Happy Eyeballs, parallel cold-start host dialing, immediate background suspend-delay cancellation after async SQLite WAL flush, background UI/ping/poller suppression with coalesced foreground resync, 60 s usage & silent quota refresh throttling, and one-shot unavailable haptic hardware latching ([#248](https://github.com/danielgaoyy/orbit/pull/248)).

---

## [0.15.20] - 2026-12-14

### Fixed
- When you steer a running Codex or Pi session, new replies and tool activity now appear below your latest instruction, including in goal mode. Earlier steps stay in place. Update both the host daemon and the client to see this fix for new steers ([#245](https://github.com/danielgaoyy/orbit/pull/245)).

---

## [0.15.19] - 2026-12-13

### Fixed
- Codex native subagents now appear in the Subagents panel while they work. Open a child to see its own messages and tool activity. If Codex only reports completion, Orbit requests the child's latest turn. A child failure leaves the parent conversation running ([#242](https://github.com/danielgaoyy/orbit/pull/242)).
- On HarmonyOS, long labels now fit within narrow panels, host cards keep their controls aligned, and split-view settings use consistent spacing ([#243](https://github.com/danielgaoyy/orbit/pull/243)).

### Changed
- On iOS and Android, open Archived Sessions from the sidebar filter menu or Settings → Fleet & Sync to browse archived conversations on a dedicated full-screen page ([#241](https://github.com/danielgaoyy/orbit/pull/241)).

---

## [0.15.18] - 2026-12-13

### Added
- One-click CLI harness updates across all 13 native coding CLIs and safe ACP Registry agents (server-resolved, shell-free update plans), one-click live model catalog refresh (including live Pi and ACP provider probing from both Settings and Composer model picker), one-click remote recommended 10-role sub-agent routing pulls (`deploy/recommended-task-routing.json`, HTTPS-only anti-SSRF), and `orbit harness` / `orbit routing` CLI subcommands across Desktop, Web, iOS, Android, and HarmonyOS ([#239](https://github.com/danielgaoyy/orbit/pull/239)).
- HarmonyOS Waves 1–5 polish & standalone Archived Sessions page: optical-weight OrbitSymbols font and native icons, Settings Master-Detail split and native Lightbox cover, 120Hz displaySync pacing and pooled Tokio N-API deferred RPCs, async race fences, and unified cache eviction ([#232](https://github.com/danielgaoyy/orbit/pull/232), [#233](https://github.com/danielgaoyy/orbit/pull/233), [#234](https://github.com/danielgaoyy/orbit/pull/234), [#235](https://github.com/danielgaoyy/orbit/pull/235), [#236](https://github.com/danielgaoyy/orbit/pull/236), [#237](https://github.com/danielgaoyy/orbit/pull/237)).

### Changed
- Streamlined mobile Usage & Quotas UI and enforced deterministic multi-account ordering across Core, Daemon, and mobile clients ([#238](https://github.com/danielgaoyy/orbit/pull/238)).
- Optimized hot paths and eliminated Rust, Windows, and mobile CI warnings ([#231](https://github.com/danielgaoyy/orbit/pull/231)).

---

## [0.15.17] - 2026-12-13

### Fixed
- Scoped Personal Agent Briefing (`needs_you`, `missions`, `other_active`, `waiting`, and badge counts) strictly to the Conversation dimension across Rust Core, Desktop, Web, iOS, Android, and HarmonyOS—excluding internal `Subagent` sessions, clearing acknowledged Conversation errors on read/dismiss, and aligning Desktop tooltips and Android sidebar badges ([#229](https://github.com/danielgaoyy/orbit/pull/229)).
- Tightened HarmonyOS stage spacing, fixed the async status wave, and enabled direct-open image previews ([#227](https://github.com/danielgaoyy/orbit/pull/227)).

### Changed
- Unified repository technical documentation, architecture specs, and `AGENTS.md` guides in English, removing vendored third-party skill files and deduplicating showcase screenshots ([#228](https://github.com/danielgaoyy/orbit/pull/228)).
- Added automated broken-link, duplicate-heading, and single-line length checks to `scripts/check-docs-index.sh`, and synced `apps/docs/src/data/landing-copy.ts` into the 16-file release version check ([#228](https://github.com/danielgaoyy/orbit/pull/228)).

---

## [0.15.16] - 2026-12-12

### Added
- Zero-Base64 binary multimodal Range streaming (`ReadMediaRange`, `MediaBinaryFrame`, and local authenticated HTTP/1.1 `206 Partial Content` media server) for images, video, audio, and PDFs across Desktop, iOS, Android, and HarmonyOS ([#225](https://github.com/danielgaoyy/orbit/pull/225)).
- O(K) upward history pagination reusing unchanged suffix turns across Rust Core and all native clients ([#225](https://github.com/danielgaoyy/orbit/pull/225)).

## [0.15.15] - 2026-12-12

### Fixed
- Prevented a divide-by-zero panic in daemon session telemetry fallback ([#223](https://github.com/danielgaoyy/orbit/pull/223)).

## [0.15.14] - 2026-12-12

### Added
- External composer footer bar with branch switcher, session/token telemetry popovers, and remaining-quota balance indicators ([#221](https://github.com/danielgaoyy/orbit/pull/221)).
- Multi-thread `/btw` side questions with per-invocation tabs and isolated warm workers ([#221](https://github.com/danielgaoyy/orbit/pull/221)).

## [0.15.12] - 2026-12-11

### Changed
- Introduced the orthogonal session activity state machine (`AgentActivityState`, `ForegroundTurnPhase`, `AgentStatus::Waiting`) across protocol, providers, daemon, client core, and all UIs ([#217](https://github.com/danielgaoyy/orbit/pull/217)).

### Fixed
- Hardened multi-host file access, Plan shelf completion lifecycle, Usage layout responsiveness, and HarmonyOS drawer-swipe arbitration ([#216](https://github.com/danielgaoyy/orbit/pull/216)).

## [0.15.11] - 2026-12-11

### Changed
- Published gzipped CLI release assets and shrank compiled static binary footprint by ~45% ([#214](https://github.com/danielgaoyy/orbit/pull/214)).

### Fixed
- Hardened remote fleet self-upgrades, surfaced live auto-compaction indicators, and enabled mobile return-key send ([#213](https://github.com/danielgaoyy/orbit/pull/213), [#214](https://github.com/danielgaoyy/orbit/pull/214)).

## [0.15.7] - 2026-12-11

### Added
- One-click interactive OAuth multi-account login, inline account switching, and quota exhaustion failover recovery ([#204](https://github.com/danielgaoyy/orbit/pull/204)).

## [0.15.6] - 2026-12-11

### Added
- Orchestrator / Executor tier pins for 10-role task routing and hardened `/btw` activity-aware turn timeouts ([#202](https://github.com/danielgaoyy/orbit/pull/202)).

## [0.15.5] - 2026-12-11

### Added
- Closed-loop Mission Workspace Conflict Radar self-resolution with cross-platform Windows and mobile parity ([#198](https://github.com/danielgaoyy/orbit/pull/198)).
- Desktop-parity multi-host iOS Sidebar and Chrome-style TopBar session tabs ([#199](https://github.com/danielgaoyy/orbit/pull/199)).

## [0.15.4] - 2026-12-10

### Fixed
- Preserved settled subagent outcomes across idle runtime cleanup, added bounded subagent admission scheduling, and upgraded Barrier-First `wait` orchestration ([#196](https://github.com/danielgaoyy/orbit/pull/196)).

---

Earlier releases (`v0.1.0` – `v0.15.3`) are listed with full auto-generated notes on [GitHub Releases](https://github.com/danielgaoyy/orbit/releases).

[Unreleased]: https://github.com/danielgaoyy/orbit/compare/v0.17.2...HEAD
[0.17.2]: https://github.com/danielgaoyy/orbit/compare/v0.17.1...v0.17.2
[0.16.11]: https://github.com/danielgaoyy/orbit/compare/v0.16.10...v0.16.11
[0.15.38]: https://github.com/danielgaoyy/orbit/compare/v0.15.37...v0.15.38
[0.15.37]: https://github.com/danielgaoyy/orbit/compare/v0.15.36...v0.15.37
[0.15.36]: https://github.com/danielgaoyy/orbit/compare/v0.15.35...v0.15.36
[0.15.35]: https://github.com/danielgaoyy/orbit/compare/v0.15.34...v0.15.35
[0.15.16]: https://github.com/danielgaoyy/orbit/compare/v0.15.15...v0.15.16
[0.15.15]: https://github.com/danielgaoyy/orbit/compare/v0.15.14...v0.15.15
[0.15.14]: https://github.com/danielgaoyy/orbit/compare/v0.15.13...v0.15.14
[0.15.12]: https://github.com/danielgaoyy/orbit/compare/v0.15.11...v0.15.12
[0.15.11]: https://github.com/danielgaoyy/orbit/compare/v0.15.10...v0.15.11
[0.15.7]: https://github.com/danielgaoyy/orbit/compare/v0.15.6...v0.15.7
[0.15.6]: https://github.com/danielgaoyy/orbit/compare/v0.15.5...v0.15.6
[0.15.5]: https://github.com/danielgaoyy/orbit/compare/v0.15.4...v0.15.5
[0.15.4]: https://github.com/danielgaoyy/orbit/compare/v0.15.3...v0.15.4
