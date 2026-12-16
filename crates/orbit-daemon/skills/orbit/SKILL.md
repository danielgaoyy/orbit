---
name: orbit
description: Orchestrate multi-agent workflows, isolated git worktrees, terminals, schedules, heartbeats, and cross-host delegation using Orbit MCP tools or the orbit CLI.
---

# Orbit Orchestration Reference

Use Orbit's built-in MCP tools (or the `orbit` CLI) to coordinate multiple AI coding agents across providers, isolated worktrees, and connected hosts.

## Core Principles

1. **Discover before delegating:**
   - Call `list_profiles` first and read each profile's `when_to_use` notes to pick the best specialist for planning, implementation, UI work, or independent review.
   - If no profile matches, call `list_providers` and `list_models` to choose an available provider/model, and tell the user which fallback you chose.
   - For multi-machine work, call `list_hosts` to discover reachable remote hosts (`host_id`).
2. **Isolate parallel edits with Worktrees:**
   - When multiple workers edit files concurrently, call `create_workspace` with `isolation: "worktree"` (prefer `base_ref: "origin/main"` or the repository's default remote branch) for each independent task, then pass that `workspace_id` into `create_agent`.
   - Read-only research or review workers can share the caller's workspace (omit `workspace_id`).
3. **Reactive async wakeup by default — NEVER poll status in a loop:**
   - `create_agent`, `send_agent_prompt`, and `spawn_workspace_peer` run asynchronously and automatically register a durable finish notification (`notify_on_finish: true` by default). After launching subagent(s), continue independent work or **end your turn (call no more tools)** and let Orbit wake you automatically with an `<orbit-system>` notification as each worker finishes, fails, or requests permission (no straggler blocking).
   - **Never poll** `orbit_agent(action="status"|"activity"|"list")` or `workspace_peers` in a loop: finish notifications queue while your turn is active and deliver once your turn ends, so polling inside the same turn delays delivery.
   - Only when you explicitly need an in-turn synchronization barrier (or when running as a standalone external MCP client where `notify_on_finish: false`), pass `wait=true` or make a single `orbit_agent(action="wait", agent_ids=[...], wait_mode="all"|"any", timeout_seconds=600, break_on_permission=true, break_on_error=false)` call (supports up to `1800s`, suppresses duplicate finish notifications for settled workers, and yields nested subagent concurrency slots without deadlocking).
   - Orbit bounds host-wide concurrent managed subagents (`max_concurrent_subagents`, default `8`) and nesting depth (`max_subagent_depth`, default `4`); pass `max_duration_secs` on `create_agent` when a worker needs a hard timeout.
4. **Keep finished subagents inspectable — don't archive them automatically:**
   - Leave finished subagents unarchived so the user can inspect their `Finished` / `Failed` outcome, transcript, and diff in the Overview panel (Orbit automatically reclaims idle provider processes via idle runtime cleanup without hiding the subagent).
   - Only call `orbit_agent(action="archive")` when the user explicitly asks to dismiss/hide a subagent from Overview; reserve `orbit_agent(action="kill")` for force-stopping an active runaway turn (marks it `Stopped`).
5. **Inherit permission modes by default:**
   - Omit `mode` (or pass `"inherit"`) on `create_agent`, `spawn_workspace_peer`, `orbit_schedule`, and `orbit_workflow` so child agents inherit your calling session's active permission mode (e.g., `full_access` propagates automatically; a subagent cannot escalate above its parent's mode).
   - For read-only reviews or analysis under a `FullAccess` session, omit `mode` and state the no-edit scope in `initial_prompt` — reserve explicit `mode: "plan"` (or a `Plan` profile) for intentional interactive Plan mode.
6. **Handle permission checkpoints cleanly:**
   - When a worker requires tool approval, Orbit sends you a `<permission-request>` notification with `agent_id`, `host_id`, and `request_id`.
   - Review the requested tool/command: if safe, non-`human_only`, and aligned with the delegated task, call `orbit_control(action="respond_permission", ...)`; if high-risk, `human_only`, or ambiguous, escalate to the human user.
7. **Keep long tasks moving with Heartbeats & Schedules:**
   - Use `create_heartbeat` to periodically wake yourself (e.g., every `10m`) while monitoring builds/migrations, and call `delete_heartbeat` once done.
   - Use `create_schedule` for recurring fresh-agent jobs (daily triage, maintenance checks).
