---
name: orbit-committee
description: Fan out a hard engineering problem to two independent agents from different model families for read-only analysis, synthesize the best plan, implement it, and run an independent review.
---

# Orbit Committee Planning & Execution

Use multiple distinct model families to eliminate blind spots on high-stakes architecture, debugging, or refactoring problems.

## Steps

1. Call `orbit_control(action="list_profiles")` and `orbit_control(action="list_providers")`. Select **two** analysis configurations, strongly preferring **different provider families** (e.g. Claude Code + Codex, or Antigravity + Codex). Note: selecting a `Plan`-mode profile intentionally restricts that worker to Plan mode.
2. Launch two parallel read-only workers via `create_agent` in the current workspace while **omitting `mode`** (so workers inherit your session's active permission mode instead of stalling on interactive Plan prompts; only pass `mode: "plan"` when the user explicitly requests Plan mode) and explicitly instructing both **not to edit, create, or delete any files**. Give both the exact problem statement and require concrete root-cause analysis, trade-offs, risks, and step-by-step plan.
3. End your turn to let Orbit wake you asynchronously as each worker finishes — never poll `orbit_agent(status/activity)` in a loop and never guess a wall-clock timeout for workers (only call a single `orbit_agent(action="wait", agent_ids=[id_1, id_2], wait_mode="all", break_on_permission=true)` when you explicitly need an in-turn barrier).
4. Synthesize both analyses into a unified, superior plan — explicitly calling out where the two agents agreed, disagreed, and how you resolved conflicts. Leave finished reviewers unarchived so the user can inspect their analyses in Overview (Orbit reclaims idle runtimes automatically); reserve `kill` for force-stopping an active runaway turn.
5. If implementation was requested, either implement directly or delegate into an isolated worktree via `create_workspace(isolation="worktree")` + `create_agent`, then trigger an independent reviewer agent on the final diff before reporting back.
