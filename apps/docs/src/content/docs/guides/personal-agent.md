---
title: Personal Agent & IM Dispatch
description: Orchestrate Claude Code, Codex, Antigravity, Pi, and ACP subagents across every host through one persistent Personal Agent with 10-role routing, multi-account failover, and zero-webhook IM cards.
---

Orbit centers multi-host engineering around **Personal Agent** — one persistent coordinator that orchestrates work across your entire fleet.

Instead of opening separate SSH shells and copying context by hand between Claude Code on your Mac, Codex on a Linux build server, and Antigravity on a cloud GPU, you talk to **one persistent coordinator**. It sees every online machine, chains specialist agents in parallel or in sequence, arms conditional wakeup timers, and interrupts you only for high-signal human decisions.

## Personal Agent Home & Briefing Rail

Opening **Personal Agent** in Orbit Desktop (from the sidebar or `⌘⇧O` / `Ctrl+Shift+O`) opens your live Personal Agent conversation alongside a docked **Briefing Rail**:

- **Needs you**: Surfaces Tier-3 human-only approvals, plan reviews, and errored workers with one-click Allow / Deny / View actions, safe batch approvals for low-risk requests, and inline **Personal Agent recommendations** explaining why a request should be approved or denied.
- **In progress**: Groups active cross-host missions with involved hosts, progress counters, live diff stats, and latest step previews. Click any worker to preview its live stream in the Right Side Panel without leaving your Personal Agent thread (`⌘/Ctrl+Click` jumps directly to the session).
- **Handled for you**: Audits decisions automatically resolved by your Personal Agent, Guardian Tier-1, or persistent permission rules with timestamp, worker, risk level, reason, and one-click session inspection.
- **Waiting & Hosts**: Tracks armed conditional timers, active goals, background tasks, and a live `online/total` host strip.
- **Adaptive catch-up**: Shows a dismissible summary of completed tasks and auto-handled decisions when you return, and collapses cleanly into a TopBar capsule popover on narrow windows.

## Global fleet election & cross-host context

- **Any online host can lead**: Elect your home Mac Studio, an always-on Mac mini, or a cloud build box as your single global Personal Agent. Your selection syncs across Desktop and mobile via encrypted Cloud Sync.
- **Live incremental fleet awareness**: The Personal Agent continuously tracks online hosts, discovered projects, active Mission Workspaces, worker statuses, and pending approvals using compact incremental updates.
- **Zero-SSH remote context inspection**: Before dispatching work to a remote machine, the Personal Agent inspects remote `AGENTS.md`, `README.md`, directory trees, and Git branches directly over Orbit's encrypted mesh — no manual SSH or file copying required.

## Parallel Mission Workspaces & non-interrupting delivery

When a task spans multiple modules or hosts, Orbit enforces parallel-first collaboration invariants:

1. **Isolated Git worktrees**: Workers fork into dedicated Git worktrees (`orbit fork --worktree`) so multiple agents edit cleanly in parallel without colliding on uncommitted files.
2. **CAS-protected shared `BOARD.md` & Conflict Radar**: Peers coordinate decisions through section-scoped Compare-And-Swap board updates, and Orbit's Conflict Radar detects and helps resolve overlapping file edits automatically.
3. **Non-interrupting async delivery**: Human steer inputs can guide or redirect a turn immediately, whereas asynchronous subagent completion reports always queue safely in FIFO order without cancelling your coordinator's active turn.
4. **Explicit barrier waits**: Coordinators can wait synchronously on a batch of parallel workers (`orbit wait` / MCP `wait`) with automatic early break on permission gates and deadlock-free concurrency slot yielding.
5. **Calm timer waits & handle aliases**: Sessions holding armed background timers remain idle and immediately talkable without fake loading spinners, and renaming an agent's `@handle` preserves historical aliases so pending messages and timers keep routing cleanly.

## 10-Role Task Routing & Multi-Account Failover

- **Zero-config 10-role routing**: Configure defaults under **Settings → Agents** (with simple **Orchestrator** / **Executor** tier pins plus expandable per-role rules across `architecture`, `coding`, `debug`, `qa_verify`, `ui_design`, `research`, `writing`, `proofread`, `frontier`, and `quick`).
- **Same-harness multi-account slots**: Add up to 3 extra isolated account slots per provider alongside your host's auto-detected default login. When one account hits its subscription quota, Orbit intercepts exhaustion cleanly and offers one-click in-place account switching with prompt replay and full conversation continuity.

## 3-Tier Guardian escalation

To keep autonomous fleets safe without approval fatigue, Orbit enforces a strict three-tier approval ladder:

| Tier | Risk Level | Handling Path |
| --- | --- | --- |
| **Tier 1** | Low (read-only tools, workspace tests, allowlisted commands) | Automatically approved by Guardian with an audit trail. |
| **Tier 2** | Medium (scoped writes, package installs, branch operations) | Pre-reviewed by your Personal Agent / Guardian classifier with workspace context. |
| **Tier 3** | High / Critical (credential access, destructive ops, production deploys, secret rotation) | **Protocol hard-blocked from auto-approval.** Always escalated to a human in Orbit's DecisionDock and mirrored to your IM interactive card. |

## Zero-public-webhook IM long connections

Orbit embeds pure-Rust outbound WebSocket runners so your Personal Agent stays reachable from mobile IM apps **behind home or corporate NATs without exposing a public port or webhook URL**:

- **Slack Socket Mode (WSS)**: Outbound app-level token connection handling events and interactive approval payloads with instant ACK.
- **Discord Gateway v10 (WSS)**: Outbound gateway connection with jittered heartbeat watchdog, resume support, and Ed25519 signature verification when HTTP interactions are enabled.
- **Feishu / Lark WebSocket Long-Connection**: Outbound binary frame connection with chunk reassembly, sub-3s ACK, event deduplication, and bidirectional interactive cards for **Tier-3 approvals**.

All connection URLs and query credentials (such as Slack tickets or Feishu access keys) are scrubbed automatically before logging or persistence.
