# Mission Workspace Collaboration, Worktree Isolation & Orchestration

Authoritative engineering invariants for parallel multi-agent collaboration inside Mission Workspaces (`crates/orbit-daemon/src/{workspace_board,workspace_organizer,workspace_cluster,worktree_handoff,timers,messaging,personal_router}.rs` and `crates/orbit-store/src/{workspace_sync,orchestration,timers}.rs`).

---

## 1. Parallel-First Execution & Worktree Isolation

- **Isolate parallel edits early**: When multiple peers work on distinct tasks in the same repository, branch into isolated `git worktree` checkouts from the same base ref rather than serializing or mutating uncommitted files in a shared checkout.
- **Explicit worktree opt-in for local conversations**: Auto-Clustering (`workspace_cluster.rs::evaluate_auto_cluster` and `lifecycle.rs`) must never silently attach a local (`worktree = false`) conversation onto an isolated `is_worktree = true` workspace unless the caller already targets that exact worktree `cwd`. New sessions default to local checkouts across Desktop, Mobile, and Rust UI preferences (`default_use_worktree = false`) unless explicitly enabled.
- **Worktree labels**: Forking a peer via `orbit_agent(action="fork", worktree=true)` keeps the child inside the same `workspace_id`, attaches `orbit.worktree_branch` and `orbit.worktree_source_cwd` (normalized to the primary checkout root via `resolve_git_main_checkout_root` to support nested forks), and emits `PeerJoined`.
- **Bidirectional Worktree Handoff (`worktree_handoff.rs`)**: Transfers finished changes safely back into the target checkout with automatic backup refs and conflict-aware `dry_run` / `apply` / `move` modes. `PreviewWorktreeHandoff` and `ExecuteWorktreeHandoff` accept `source_agent_id` to bind the exact peer worktree.

---

## 2. Shared `BOARD.md`, CAS Updates, `reset_board` & Conflict Radar

- **Section-scoped CAS**: Each Mission Workspace maintains a shared `BOARD.md` (`workspace_board.rs` / `workspace_sync.rs`). Section edits pass `section` and `expected_revision` so concurrent Compare-And-Swap updates never silently overwrite peer progress.
- **Atomic goal sync**: `update_workspace_goal_and_board` and `upsert_workspace_board_with_cas` keep `workspaces.mission_goal` and `## Goal` inside `BOARD.md` consistent within a single SQLite transaction.
- **Phase resets (`reset_board` + `BOARD.history.md`)**: Long-lived workspaces start a fresh phase via `orbit_workspace(action="reset_board")` or `WireMessage::ResetWorkspaceBoard` — archiving substantial prior notes into `$ORBIT_HOME/workspaces/<ws_id>/BOARD.history.md`, writing a clean `BOARD.md`, and advancing `workspaces.board_reset_seq` while leaving sidebar conversation history untouched.
- **Conflict Radar self-resolution**:
  - `orbit_protocol::compute_active_workspace_conflicts` provides the order-independent SSOT across daemon and all clients, paired with `WorkspaceEventKind::ConflictResolved` and `WireMessage::ResolveWorkspaceConflict`. Idle conflicts decay automatically after 30 minutes (`WORKSPACE_CONFLICT_IDLE_DECAY_MS`).
  - Agents resolve conflicts autonomously via `orbit_workspace(action="resolve_conflict", file_path?, resolution?)` (Guardian Tier-1 auto-allowed), recording a watermark in `recent_workspace_file_editors` so subsequent single-peer edits do not re-trigger false alerts.
  - Clean `execute_worktree_handoff` runs and member archiving/removal (leaving `<= 1` active peer in the checkout) auto-resolve stale conflicts via `auto_resolve_stale_workspace_conflicts`.
  - Windows paths normalize uniformly across Rust and all clients by stripping `\\?\` / `\\?\UNC\`, converting `\` to `/`, stripping leading `./`, and comparing Windows drive/UNC paths case-insensitively.

---

## 3. Historical `@handle` Aliases

Renaming a session's title or `@handle` must never break existing peer references, routes, or armed `sender:<handle>` conditional timers:

1. **Atomic alias persistence**: `set_agent_handle`, `set_agent_semantic_identity_with_options` (`workspace_sync.rs`), and `update_agent_fields` (`orchestration.rs` — backing `WireMessage::UpdateAgent`, `update_agent_with_handle`, and `orbit_agent(action="update")`) must append any non-empty previous handle into `labels["orbit.handle_aliases"]` inside the same SQLite transaction.
2. **End-to-end alias resolution**: Peer lookup helpers and `ConditionalTimerEngine` (`timers.rs`) match both the active `handle` and all entries in `orbit.handle_aliases`.

---

## 4. Peer Messaging & Anti-Echo Guarantees

- `message_peer` defaults to `notify_on_finish = false` to prevent infinite ping-pong wakeup chains; pass `notify_on_finish = true` only when the sender explicitly needs an async completion callback. Independent visible sibling subscriptions never render an `Idle` sender as working.
- **Non-interrupting default delivery**: `message_peer`, `send_agent_prompt`, and `orbit send` (when `ORBIT_AGENT_ID` is set) default to `active_turn_behavior = queue`. Persisted finish notifications (`finish_subscriptions.rs`) coalesce and deliver via `Queue`, logging only `Enqueued ... notification` (never logging message bodies or cancelling an active parent turn).

---

## 5. Session Sovereignty (`SessionTier`) & Personal Agent

- **Zero surprise sidebar threads**: `SessionTier` (`orbit-protocol/src/router.rs`, persisted in `labels["orbit.session_tier"]`) partitions sessions into `Conversation`, `Subagent`, `PersonalRouter`, and `Automation`. **Only humans and `PersonalRouter` can create sidebar-visible `Conversation` threads.** Child sessions spawned by regular conversations or subagents lock to `SessionTier::Subagent` (hidden from sidebar/auto-grouping, bubbling pending permission badges to the root `Conversation`). Archiving a parent never auto-promotes children via `detach_agent`.
- **CLI & Wire Session Sovereignty hardening**: Non-interactive/headless `orbit run` without `$ORBIT_AGENT_ID`, `--parent`, or explicit `--conversation` defaults to hidden `background = true` (`SessionTier::Automation`, never polluting sidebar threads/folders or recording `last_human_prompt_at`); headless `orbit fork` attaches to `source_agent_id`. CLI commands (`run`, `fork`, `send`, `schedule`, `heartbeat`, `profile`, `mcp`) recover stripped `$ORBIT_AGENT_ID` from same-home/server Linux ancestor `/proc/<ppid>/environ` metadata, reject `--conversation` and `--auto-approve` for non-router agents, and prevent `--parent` spoofing. Server-side `WireMessage::CreateAgent` / `ForkAgent` strip untrusted `orbit.session_tier` / `orbit.routed_by_*` labels on child spawns and enforce `max_subagent_depth` and parent `SessionMode` authority ceilings identically to Orbit MCP.
- **`routed_by` & manual reclaim**: Conversations dispatched by `PersonalRouter` carry `labels["orbit.routed_by_agent"]` (`parent_agent_id = None`, `SessionTier::Conversation`) so local and remote dispatches appear consistently in the sidebar and pass Tier-2 ownership validation. Completed conversations are archived/reclaimed only on explicit user request (`reclaim_conversation` / `WireMessage::HarvestConversation`).
- **Global Personal Agent election & Fleet Atlas**: Users elect any online host as the global `AgentRole::PersonalRouter` (`primary_router_selection`), backed by a persistent role prompt (`SessionLaunchConfig.system_prompt_append`). `PersonalRouterManager` aggregates online hosts, projects, curated workspaces (`mission_goal`), and active conversations into incremental `<orbit-fleet-state>` / `<orbit-fleet-delta>` updates, paired with `orbit_control(action="list_projects" | "inspect_project_context")`.
- **Timer-waiting idle invariant**: Sessions holding only armed timers (`AgentActivityState::WaitingForTimer`, `has_armed_timers == true`) stay foreground-idle (`is_running == false`) and immediately talkable without spinners or Stop buttons.
- **3-Tier Guardian & IM cards**: Tier-1 low-risk tools auto-approve; Tier-2 medium-risk gates may be pre-reviewed by the owning Personal Agent; Tier-3 (`High`/`Critical`) is protocol-hard-blocked from auto-approval, strips `allow_always`, and escalates to native DecisionDock and outbound IM interactive cards (Feishu/Lark, Slack Socket Mode, Discord Gateway).

---

## 6. Reactive Async Wakeup & Wait-Barrier Subagent Orchestration

- **Reactive-first async wakeup & anti-polling contract**:
  - `create_agent`, `send_agent_prompt`, and `spawn_workspace_peer` default to durable async finish notifications (`notify_on_finish=true` for managed callers) and return explicit `next_step` guidance directing callers to end their turn (or continue independent work) rather than polling `status`/`activity` in a loop.
  - Because Antigravity (`agy`) loads external MCP tools lazily without injecting MCP `initialize.instructions` into context, `driver_supervisor.rs` appends a compact static `<orbit_mcp_orchestration>` directive via `_meta.antigravity.systemPrompt.append` for MCP-enabled non-router Antigravity sessions (preserving Claude `/btw` prompt-cache parity, Codex `developer_instructions`, and generic ACP first-turn prompts).
  - Active-inspection calls (`get_agent_status`, `get_agent_activity`, `read_peer_context`, `list_agents`, and `workspace_peers` rosters over watched active targets; skipped for `/btw` side read-only tokens) inspect `FinishSubscriptionManager::has_active_watch` and track bounded per-target consecutive polls (`record_active_status_poll`), emitting host/mesh-aware non-polling `next_step` guidance on first peek and escalating to `polling_detected: true` (`poll_count >= 2`) on repeated checks until the target settles, awaits permission, is cancelled/archived, or is awaited via `wait`.
- **Explicit activity-aware wait primitive (`orbit_agent(action="wait" | "await")`)**: Accepts `agent_ids`, `wait_mode="all" | "any"`, optional `timeout_seconds=1..=1800` (fixed checkpoint window), optional `idle_timeout_seconds=1..=1800` (defaults to `120s` inactivity reset on live progress events up to the `1800s` transport ceiling when `timeout_seconds` is omitted), `break_on_permission=true`, `break_on_error=false`, `suppress_finish_notifications=true`, and `max_response_chars=200..=16000`. When a checkpoint window elapses while targets are still active, `wait` sets `checkpoint_reached: true`, `workers_killed: false`, and per-worker `outcome: "still_running"` enriched with liveness telemetry (`last_activity_secs_ago`, `active_tool_name`, `is_making_progress`, `stall_suspected`, `repeated_failure_count`) so callers never mistake active workers for failed/killed runs. `create_agent` omits `max_duration_secs` from LLM MCP schemas so orchestrators never guess preset wall-clock limits; `create_agent`, `send_agent_prompt`, and `spawn_workspace_peer` also expose inline `wait=true` for callers that need an in-turn barrier or run as standalone external MCP clients (`notify_on_finish=false`).
- **Zero false settles & deadlock-free concurrency**:
  - `send_agent_prompt(wait=true)` captures the target's `latest_seq` baseline before dispatch (`min_settled_seq`), flushes local queues immediately, and returns only after the new turn settles (falling back to async finish notification on timeout unless disabled).
  - Nested subagent waits temporarily yield concurrency slots via `SubagentScheduler::suspend_for_wait`. Non-top-level spawns enforce `OrchestrationConfig.max_subagent_depth` (default `4`, `0` = unlimited), rejecting excess recursion with `subagent_depth_limit_exceeded`.
  - Any target entering `AwaitingPermission` breaks the wait immediately with `pending_permissions` (`break_on_permission`); `orbit mcp` stdio bridge uses a `1920 s` HTTP timeout to cover the `1800 s` wait cap.
- **Clean remote kill & accurate attribution**:
  - `orbit_agent(action="kill")` uses `WireMessage::KillAgent` across hosts (falling back to `ArchiveAgent` on legacy daemons, never `DeleteAgent`). Caller-initiated archive/reclaim/kill silently revokes finish subscriptions with zero `"was closed"` / `"was archived"` echo.
  - `ToolCallDetail::Subagent` and `SessionSubagentEntryView` persist target `provider`, `model`, `error_preview`, and `updated_at_ms` so failed spawns report accurate attribution and all four clients keep active/permission items pinned above recency-sorted terminal outcomes.
- **Required verification**: Changes in these modules must pass `pitfall_05`, `pitfall_08`, `pitfall_19`, `pitfall_20` (`e2e_pitfall_regressions`), `e2e_workspace_sync_and_worktree`, and `e2e_orchestration`.
