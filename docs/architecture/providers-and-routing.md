# Provider Drivers, Turn Ordering, `/btw` Engine & Task Routing

Authoritative specification for `crates/orbit-providers` and the provider-facing orchestration modules in `crates/orbit-daemon`. Process isolation, shim ledgers, state SSOT, and fleet transport live in [`daemon-and-shim.md`](daemon-and-shim.md).

---

## 1. Provider Driver Matrix & Unified Runtime

All 5 shim-backed drivers share `crates/orbit-providers/src/driver/actor_common::ActorRuntimeCore`, persistent `ActorDeadline` timers, `submit_planned_control_batch`, bounded `ToolCallCache`, and unified `ReattachSegmentGuard` hydration:

| Driver | Protocol / Transport | Key Notes |
| --- | --- | --- |
| `claude.rs` | `claude` `stream-json` stdio | Private MCP config in `$ORBIT_HOME/runtime/claude-mcp-*.json` (`0600`); `/internal/pre-tool-use` enforces explicit `Deny` rules and `PreToolUse` hooks |
| `codex.rs` | `codex app-server` JSON-RPC 2.0 | Per-`CODEX_HOME` startup mutex buckets; carries approval/sandbox policy across `thread/resume` |
| `antigravity/` + `agy_watcher.rs` | `agy` ACP stdio + byte-offset `transcript_full.jsonl` | Dedicated single-instance `orbit-agy-watcher` control thread (non-recursive leaf watches, lock-free routing table preventing AB-BA deadlocks), `PostWakeupAcpReplayFilter` idempotent replay dedup, `AgyProbeGuard` mutex + file lock preventing OAuth token race logouts |
| `pi.rs` | `pi --mode rpc` | Private MCP config in `$ORBIT_HOME/runtime/mcp-pi-*.json` (`0600`), isolated via `PI_CODING_AGENT_DIR` + `--session-dir` |
| `acp/` (`acp_registry.rs`, `acp_callbacks.rs`) | Universal ACP stdio (34+ agents) | Unified engine via `AcpCallbackHost` exposing workspace-isolated `fs/read_text_file`, `fs/write_text_file`, and PGID-isolated `terminal/*` callbacks |

### Codex native subagents

The Codex driver uses the child thread ID to merge `subAgentActivity`, `collabAgentToolCall`, and `thread/started` notifications with explicit parent lineage. A completed launch item can describe a running child. Orbit displays the child in the parent's Subagents view and routes its messages and tool updates to a separate read-only timeline. Child turn completion never settles the parent turn.

For a terminal activity marker, the driver can request the child's latest turn with `thread/turns/list` to fill in missing output. This optional read neither resumes the child nor blocks parent completion. Servers without this method still provide the activity card and any live events.

### Auth Fingerprinting, Tool Discovery & Schema Gates

- **Credential change detection (`auth_fingerprint`)**: Computes stable SHA-256 identity fingerprints across `agy`, Codex, and Claude credentials (ignoring routine access-token refreshes). External account switches or logouts immediately invalidate quota/model caches, reset stale `quota_samples`, and broadcast `QuotasUpdated` / `ProviderModelsUpdated`.
- **Deferred tool discovery (`orbit_tool_search`)**: Sessions boot with a fixed compact `Core` pack (preserving prompt caches without mid-session `tools/list` churn; `orbit_goal` attaches automatically when a goal is active). Seven extension packs (`orbit_browser`, `orbit_schedule`, `orbit_workflow`, `orbit_goal`, `orbit_terminal`, `orbit_artifact`, `orbit_lsp`) load on demand via `orbit_tool_search(action="search" | "call")` while enforcing full `McpToolPolicy`, hooks, and permission checks.
- **Strict MCP schema gate**: `all_mcp_tool_schemas_satisfy_strict_provider_validation` ensures every built-in MCP tool satisfies strict OpenAI / Gemini JSON Schema requirements (arrays require `items`, objects require non-empty `properties`, no typeless schemas).
- **SEP-1865 MCP Apps**: `mcp_servers.rs` and `artifacts.rs` fetch `ui://` resources (`ReadMcpResource`) and dispatch server-bound tool calls (`CallArtifactMcpTool`).

---

## 2. Turn Ordering, Non-Destructive Steer & Permission Parity

### Zero Off-By-One & Delivery Lifecycle

- All 6 providers emit `PromptDeliveryUpdated` through `Queued -> Dispatched -> Settled / Dropped` (`Settled` strictly precedes `StatusChanged(Idle)`).
- `DriverCommand::SendPrompt` distinguishes `PromptOrigin::Human` from `PromptOrigin::Agent`.
- **Option A gate queueing**: When a session holds pending permissions, questions, or a Codex synthetic plan gate, `ActiveTurnBehavior::Steer` across all providers **never drops the prompt, never writes mid-gate frames, and never cancels approval cards** — it queues into high-priority `pending_human_steers` and drains automatically once all gates resolve.
- **Multi-gate invariant**: Resolving one permission/question resumes `Running` / `Idle` only when all pending gates reach zero; otherwise status stays `AwaitingPermission` pointing to the next pending `request_id`.
- **Non-destructive steer by provider**:
  - `Antigravity`: Native concurrent `session/prompt` injection (zero `session/cancel`, zero background/subagent teardown; falls back to high-priority queue if rejected). Passive `Waiting` turns accept new prompts directly while preserving background tracking.
  - `Claude Code`: Serializes human steers through `pending_human_steers` with a single `cancel_queued: false` turn interrupt to prevent `"result"` misalignment.
  - `Codex` / `Pi`: Uses native non-destructive mid-turn steer when an active foreground turn is running with zero pending gates.
    After a confirmed shim write, the driver includes the human prompt's stable `message_id` in the running turn's delivery updates (buffered behind the unfinalized prompt so `UserPrompt` commits strictly before `AgentMessageDeliveryUpdated` across tail pagination). The daemon retains the prompt's distinct dispatch ID for idempotency and recovery. The steer stays within the current provider turn and goal iteration. Dispatch alone cannot establish whether the model followed the instruction.
    For Codex, the daemon persists `provider_turn_id` (`DriverEvent::NativeTurnBound`) in `turn_lifecycle` and hydrates `native_turn_id` on cold reattach; when reattaching to a live turn whose `provider_turn_id` was not yet persisted (e.g. rolling upgrade from an older daemon), the driver recovers `native_turn_id` from live thread-matching `params.turnId` notifications/requests or an on-demand `thread/turns/list` (`itemsView: "notLoaded"`) probe and immediately promotes pending ungated reattached human steers into `turn/steer` (clearing `driver_deferred_prompts` on delivery), while preserving startup-window `pending_human_steers` ordering before `turn/start` settles.
  - `ACP`: Downgrades steer to high-priority non-destructive queueing (ahead of agent queues, zero `session/cancel`).
  - **Agent-origin messages (`PromptOrigin::Agent`)**: Always use non-interrupting FIFO queueing (`Steer` downgrades to `Queue`).
- **Preserve-queue interrupt (`DriverCommand::InterruptAndDrainQueue`)**: Stops a stalled turn while keeping queued prompts intact; hard `Interrupt` cancels the turn and clears queued items.
- **Server auto-drain order**: On `Idle`/`Waiting`, daemon checks zero pending human gates and `!suppress_auto_drain`, evaluates `PrePromptSubmit` hooks, ensures driver liveness, pops SQLite queue rows atomically, and re-queues to front (`requeue_agent_prompt_front`) on transient failure.

### Permission Mode Inheritance & `FullAccess` Multi-Layer Parity

- Account-wide `OrchestrationConfig.default_session_mode` (synced via `WireMessage::SetAccountDefaultMode`) is inherited by `create_agent`, `dispatch_conversation`, `spawn_workspace_peer`, workflows, schedules, and `orbit run` whenever `mode` is omitted or `"inherit"`.
- Spawn schemas accept `"inherit"` while runtime target schemas (`send_agent_prompt.session_mode`, `orbit_agent.mode`) reject `"inherit"`. `ProfileModeResolution::Exact` + `orbit.mode_exact` prevent profiles from silently overriding explicit `"ask"` or downgrading `FullAccess`.
- Agent-originated delegation and mode-change tools enforce server-side caller ownership and permission ceilings using per-agent HMAC-SHA256 MCP Bearer tokens (`orbit_ag_<agent_id>.<mac>`).
- `SessionMode::FullAccess` maintains multi-layer parity across harnesses (explicit native plan/accept-edits exit on Antigravity & canonical ACP mode mapping, `approval_policy="never"` + `danger-full-access` on Codex, defense-in-depth daemon auto-allow strictly *after* `PreToolUse` hooks, explicit `Deny` rules, and `plan_approval`/`human_only` gates).
- Managed subagent scheduling (`SubagentScheduler`) enforces host-wide `max_concurrent_subagents` (default `8`, max `64`, `0` = unlimited), 3-permit cold-start burst smoothing, bounded transient startup backoff (`1s`/`3s`), RAII wait-slot yielding (`SubagentWaitSlotGuard`), and unbounded-by-default execution paired with activity-aware stall/loop monitoring (`subagent_stall_warn_secs`, `subagent_stall_pause_secs`, `subagent_loop_warn_threshold`) across subagents and workflow steps (`DEFAULT_STEP_TIMEOUT_SECS = 0`).

---

## 3. Autonomous Goal Engine (`/goal`)

Implemented across `crates/orbit-daemon/src/goals.rs`, `crates/orbit-protocol/src/goals.rs`, and `crates/orbit-store/src/goals.rs`:

- **Clean conversation UX**: `/goal <objective>` renders as a normal user bubble with a `/goal` badge while keeping `<GOAL_DIRECTIVE>` hidden for the model; autonomous follow-ups render as collapsed `Target` nodes.
- **Recoverable `Paused` state machine**: Default `max_duration_secs = 0` (no forced 1-hour wall-clock kill; tracks `active_duration_secs`), default turn budget `25` (up to `200`). Exhausted budget, 3 consecutive verification failures, user interrupt, `Error`, or account quota exhaustion (`ConversationFailoverUpdated` blocked/exhausted) transition to `GoalStatus::Paused`; resuming resets failures and extends budget. Auto-paused goals (`paused_by_user == false`) automatically resume once the agent switches to a new account slot (either continuing after replayed `blocked_prompt` or immediately spawning the next verification/continuation step when `Idle`).
- **Dual-track completion gate**: Runs deterministic `verify_command` when configured, or falls back to an isolated zero-tool LLM evaluator (`HardenedCliGoalEvaluator` with random nonce anti-injection and strict `{ok, impossible, reason}` verdict). Supports live objective updates (`UpdateGoalRun`) and atomic replacement (`replace_existing`).

---

## 4. Warm OS-Sandboxed `/btw` Side-Session Engine

Implemented in `crates/orbit-daemon/src/side_session.rs`, `side_context.rs`, `crates/orbit-providers/src/side_session.rs`, and `crates/orbit-shim/src/sandbox.rs`, completely isolated from parent `orbit-shim` sockets:

- **Default-on OS isolation**:
  - **Linux**: `bubblewrap` (`>= 0.8` / kernel `>= 5.11`) disk-backed copy-on-write overlays over `$HOME` and `<cwd>` (`KernelOverlay`, falling back to `KernelReadOnly` on `bwrap 0.6.x`), hiding `$ORBIT_HOME` (selectively mounting only the single validated active account-slot directory when a file-backed isolated slot is used), IPC sockets, and expanded credentials while preserving literal `--chdir <cwd>` for prompt-cache hits.
  - **macOS**: Deny-default Seatbelt profile (`KernelReadOnly`) locking workspace writes, blocking config/hook poisoning (including inside the active isolated account slot), and restricting `mach-lookup`.
  - **Fallback (`None`)**: Never writes `<cwd>/.orbit-scratch`; activates Smart Fallback read-only command/MCP policy. See [`security-architecture.md`](security-architecture.md).
- **Scoped read-only MCP tokens**: Claude side workers receive ephemeral 256-bit tokens (`SideMcpTokenRegistry`, pinned to `caller_agent_id`, revoked on exit). `POST /mcp/agents` keeps `tools/list` identical to parent (preserving KV cache) while enforcing `is_read_only_mcp_invocation` server-side (`JSON-RPC -32001`).
- **Provider wiring & account-slot inheritance**: Same-provider `/btw` sessions inherit the parent conversation's active account slot in strict precedence (`live_account_slot_id` of the running shim → persisted `orbit.account_slot_id` → provider default slot), while cross-provider `/btw` sessions use the target provider's default slot:
  - **Claude Code**: Warm `--resume=<parent_sid> --fork-session --no-session-persistence` wrapped in `SideSandboxCommand`.
  - **Codex**: Shared resident `codex app-server --stdio` multiplexer (`SharedCodexSideServer`) using Codex's native `readOnly` sandbox (`networkAccess: false`, `approvalPolicy: "never"`).
  - **Antigravity / ACP**: Persistent sandboxed ACP stdio workers (passing `--gemini-dir <slot>/.gemini --app-data-dir antigravity-cli` for isolated Antigravity OAuth slots and stripping `ORBIT_AGY_GEMINI_DIR`) with `AcpCallbackHost::set_side_sandbox` (`fs.writeTextFile: false`, account-slot exposure stripped from `terminal/create` child shells).
  - **Pi**: `pi --mode rpc --no-session` under `SideSandboxCommand` (`bash` enabled only when kernel-enforced).
- **Parent timeline context**: Full snapshots and incremental updates select up to 2,000 of the newest eligible SQLite events before applying the prompt character budget. Incremental updates consider only events after the worker's sync cursor and render the selected events in chronological order.
- The daemon registers a request for cancellation only while the worker is processing it. Dropping the request removes the registration and signals cancellation before releasing the turn lock. Explicit cancellation consumes the same registration. Warm follow-ups read the thread ID from SQLite, while a new worker restores recent completed answers.
- **Lifecycle & persistence**: Unified activity-aware `SideTurnClock` (`120 s` idle reset on deltas/tools/keepalives, `600 s` total ceiling; client watchdog `150 s` / `630 s`), non-deadlocking unsupported-request replies, SQLite `side_question_threads` / `side_question_entries` (7-day auto-prune, up to `MAX_WARM_SIDE_SESSIONS = 6` warm workers per parent via `thread_key`), zero-token pre-warming (`WarmSideSession`), PGID cancellation, and 1-click graduation (`PromoteSideQuestionToSession`).

---

## 5. 10-Role Task Routing & Same-Harness Multi-Account Failover

### Zero-Config Task Router (`crates/orbit-daemon/src/task_router.rs`)

- Persists `$ORBIT_HOME/task_routing.json` (`0600`, schema `v2` with automatic `v1 -> v2` migration preserving custom overrides and `project_pins`).
- Supports 10 canonical `TaskRole` values grouped into two `TaskRoutingTier`s:
  - **Orchestrator**: `architecture`, `research`, `qa_verify`, `proofread`, `frontier`
  - **Executor**: `coding`, `debug`, `ui_design`, `writing`, `quick` (plus `Custom(String)`)
- Precedence: explicit per-role `Custom` rule → tier override (`orchestrator_model` / `executor_model`) → calibrated v2 defaults with provider-scoped model matching (`preferred_model_applies_to_candidate`), bilingual intent classification, and 4-layer graceful degradation with distinct-family deduplication for `qa_verify` / `proofread` and 2-family `frontier` fan-out.
- **Remote Recommended Routing Pull (`deploy/recommended-task-routing.json`, `WireMessage::RefreshRecommendedTaskRouting`)**: Embeds `deploy/recommended-task-routing.json` as compile-time fallback and persists remotely fetched manifests to `$ORBIT_HOME/task_routing_recommended.json` (`0600` atomic write). Pulling enforces HTTPS-only non-private URLs (`validate_remote_registry_url`, redirects disabled, 15s timeout, 256 KiB cap), updates active recommended role defaults & provider model rankings while preserving explicit user custom overrides by default (or resets overrides when `reset_custom_overrides: true`), and reports baseline provenance via `TaskRoutingPolicySnapshot.recommended_source`.

### CLI Harness Updates & Live Model Refresh (`crates/orbit-providers/src/harness_update.rs`)

- Inspects all 13 native coding CLIs and installed Hermes by default, plus other installed ACP Registry agents on request (`WireMessage::ListCliHarnesses`), resolving server-side shell-free update plans (`SelfUpdate` such as `claude update` / `codex update` / `agy update` / `pi update --self` / `opencode upgrade` / `cursor-agent update` / `goose update`, or package managers `npm` / `brew` / `uv tool`, strictly rejecting shell pipelines like `curl ... | bash`). Single-harness updates filter version probes to the requested target(s).
- `orbit harness update hermes` and `orbit harness update acp:hermes` select the same installed CLI. Updates first run a fast `hermes update --check` preflight (~1–2 s) and return `AlreadyUpToDate` immediately when Hermes confirms it is on the latest release, running the full `hermes update --yes` only when an upgrade is available or `--check` is inconclusive. Only registry ID `hermes` with command `hermes` qualifies for this plan. The install hint is never executed. Other registry entries require `--include-acp` or an explicit ACP ID.
- `WireMessage::UpdateCliHarnesses` runs independent `SelfUpdate` harnesses concurrently (bounded to 4) while serializing per harness target and per package-manager lock (`npm`, `brew`, `uv`), deduplicates shared package-manager plans on batch update, and scopes post-update model refresh: native CLI updates clear `model-catalog-cache.json` and re-probe native catalogs (`probe_all_provider_models_with_options(true)`, broadcasting `DaemonBroadcast::ProviderModelsUpdated`), whereas single-ACP updates only refresh that ACP agent's models and credentials. Also exposed via `orbit harness {list, update, refresh-models}` and `orbit routing {show, pull-recommended}`.

### Hermes credentials and model selection

- The host's standard `hermes acp` installation manages its own credential pools and provider catalog. Orbit dynamically discovers all supported Hermes login methods (built-in OAuth/API-key providers, installed model-provider plugins, user-configured `custom:<slug>` endpoints, and official catalog model plugins such as `google` for `google-ai-ultra` and `gemini`) via Hermes's official `--print-runtime-command` boundary and publishes them on `ProviderMultiAccountCapability.login_methods` (`provider = ProviderKind::Acp`, zero raw secrets/paths).
- Orbit lists credentials via `hermes auth list` (mapped to `ProviderAccountSlot` entries with `provider = ProviderKind::Acp` and `slot_id = "hermes:<pool>:<id>"`), switches the active credential via `hermes auth priority <pool> <id> 0` (`SetDefaultAccountSlot`), removes or logs out via `hermes auth remove <pool> <id>` / `hermes auth logout <pool>` (`DeleteAccountSlot`), auto-installs required official catalog plugins (`hermes plugins install <plugin> --enable --yes-deps`) on demand, and launches guided OAuth (device-code, manual-code PKCE, or loopback PKCE with SSRF-validated remote loopback callback relay—automatically intercepted on native clients by `orbit-client-core`'s short-lived local loopback listener over Noise E2EE before opening the browser, with localized manual-paste fallback on Web/port-collision) or masked API-key sign-in via `hermes auth add` (with controlling-TTY detachment so `getpass.getpass` reads piped stdin cleanly without exposing secrets in `argv`). Custom commands, arguments, or environment overrides disable guided sign-in and credential mutations.
- Daemon startup warms detected accounts and the dynamic Hermes catalog (`AccountSlotsUpdated`); after any sign-in, credential mutation, or Hermes update (`acp:hermes`), the daemon refreshes Hermes credentials/login methods (`AccountSlotsUpdated`) and probes the host's ACP model catalog (`AcpAgentsUpdated`). Upgrading Hermes recycles only verified-idle Hermes shims (`close_idle_runtime`, never interrupting running turns); if an idle Hermes shim still fails `session/set_model` with a recoverable stale-runtime error (`-32603` / `Internal error` / Python import errors, excluding `session_busy` and `model_resolution_failed`), `set_agent_config_with_fast_mode` recycles the idle shim and persists the requested model so the next turn boots on the updated binary.
- Interactive JSON-RPC control rejections with a live caller waiter return the full error (including `error.data.details` when present) without emitting a duplicate permanent timeline warning notice, and `orbit-client-core` deduplicates local `seq == 0` config-error notices and prunes them once a subsequent `Ack` succeeds.

### Same-Harness Multi-Account Slots & Failover (`account_slots.rs`, `account_login.rs`)

- Persists `$ORBIT_HOME/accounts.json` (`0600`) and `$ORBIT_HOME/account_slots/<provider>/<slot_id>` (`0700`), supporting up to `MAX_ACCOUNT_SLOTS_PER_PROVIDER = 3` extra isolated slots per `(HostId, ProviderKind)` alongside auto-detected host default logins (`slot_id = "default"`), optional user-defined slot aliases (`WireMessage::RenameAccountSlot`, persisted via `default_labels` for `"default"` and `slot.label` for isolated slots), and zero credential paths or tokens serialized over wire/FFI.
- `AccountLoginManager` runs interactive sign-in (`{Start,Submit,Cancel}AccountSlotLogin`) using a `0700` local browser-interceptor shim or remote `--no-browser` / `--device-auth`, rejecting duplicate accounts and cleaning up cancelled empty slots.
- Antigravity personal OAuth slots force file-backed token storage (`AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`) and refresh the `antigravity-keyring-unavailable` bypass marker across login, status, quota, model catalog probing (`probe_antigravity_models_in_dir`), and isolated ACP sessions (supporting both `agy` 1.5+ unified `antigravity-oauth-token-unified` and legacy `antigravity-oauth-token` files, with Linux D-Bus Secret Service blocking on short-lived CLI commands and verified `/usage` fallback on unexpected `login --status` failures). Both host-default and isolated-slot Antigravity quota probes preflight with non-interactive `agy login --status` (returning `Unauthenticated` / `UnsupportedAuth` immediately without spawning `agy -p /usage`) and wrap headless `-p` commands with a Unix browser-launch suppression guard (`BROWSER` + `open`/`xdg-open` shim) so unauthenticated or revoked profiles never pop the user's desktop browser or stall for 18s. Local readiness (`probe_local_provider_readiness` + daemon enrichment) recognizes authenticated isolated slots even when the host default login is absent. Default login retains the host keyring, and isolated ACP sessions preserve the user's host `$HOME`.
- **Pool-aware exhaustion, weekly quota reporting & active-slot probing**: `orbit-protocol` (`quota_snapshot_pool_remaining_for_model`, `quota_snapshot_all_pools_exhausted`, `quota_snapshot_pool_exhausted`) isolates distinct model pools (Antigravity `Gemini Models` vs `Claude & GPT Models`; Claude Code `general` vs `opus`) so exhausting one pool never falsely marks a healthy alternate pool globally `Exhausted`. Active non-default slots currently running live shims refresh quotas on the short polling TTL (`probe_configured_slot_quotas_with_active`) rather than waiting for `spare_probe_interval_secs`.
- **New-session account selection & fork inheritance**: Explicit per-session `CreateSessionRequest.account_slot_id` (`labels["orbit.account_slot_id"]`) overrides defaults without mutating global host state; when unset, `AccountFailoverPolicy.new_session_strategy` selects either `DefaultSlot` or `LeastUsedWeekly` (picking the ready non-exhausted slot with the highest weekly remaining quota for `(provider, model)`). `fork_agent` inherits `live_account_slot_id` / `orbit.account_slot_id` onto forked children.
- Quota exhaustion (`QuotaSignalKind::EntitlementExhausted` vs transient `BurstBackoff`) is intercepted uniformly across `AgentStatus::Error`, finalized assistant banners, and warning notices—preserving `blocked_prompt` and supporting in-place Tier-1 Codex/Claude transfer, `"default" -> "default"` credential reload, and Tier-2 tail-first handoff under the same `agent_id`.
- **Scoped global default switch (`SetDefaultAccountSlot`) & safe slot deletion (`DeleteAccountSlot`)**: `SetDefaultAccountSlot` supports optional `migration_scope: Option<AccountSwitchMigrationScope>` (`NewOnly` = future sessions only; `BlockedAndIdle` = recover quota-blocked/errored/auto-paused goals and align unpinned cold sessions without disturbing healthy pinned/running sessions; `All` / `None` = full legacy propagation across all same-provider sessions). `DeleteAccountSlot` stops live shims running on the removed slot, clears its cached quota entry, atomically reassigns affected SQLite agent labels to the fallback slot (preserving `updated_at` and clearing non-portable `persistence_ref`), and reconciles active failovers. For Hermes (`provider = acp`, `slot_id = "hermes:*"`), switching priority recycles verified-idle Hermes shims alongside model catalog refresh.

---

## 6. Host UI Prefs Sync, Context Occupancy & Retry Coalescing

- **Real-time UI preferences**: `HostSyncState.client_ui_prefs` + `WireMessage::MergeHostClientUiPrefs` + `WireMessage::ReorderPinnedAgents` converge field-level LWW UI preferences across devices connected to the same daemon (paired with Cloud Vault sync in [`cloud-sync.md`](cloud-sync.md)). `ActiveTurnSendBehavior` is standardized to `Queue | Steer`.
- **Context occupancy levels**: `ContextOccupancyBreakdown` exposes canonical severity (`Normal < 70%`, `Warning 70..90%`, `Critical >= 90%`) across all clients.
- **Transient API retry coalescing**: Consecutive transport/capacity retry notices within a turn coalesce in place into a single `TimelineItemView::Notice` carrying `RetryNoticeView` (`attempt`, `max_attempts`, `merged_count`, `recovered`), collapsing cleanly once progress resumes.
- **Required regression coverage**: Changes to turn ordering, steer, reattach, settlement, or routing must pass `e2e_pitfall_regressions`, `e2e_orchestration`, and `e2e_routing_and_failover` (see [`../engineering/testing-and-ci.md`](../engineering/testing-and-ci.md)).
