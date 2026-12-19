---
name: orbit-advisor
description: Get an independent read-only second opinion or diff review from another Orbit agent without modifying any files.
---

# Orbit Advisor (Independent Second Opinion)

Spawn a fresh, unbiased reviewer agent to critique a design, migration plan, or git diff without touching files.

## Steps

1. Call `orbit_control(action="list_profiles")` (or `list_providers` + `list_models`) to choose a reviewer configuration (prefer a different provider family from your own when available). Note: if you select a `Plan`-mode profile, that profile will intentionally restrict the reviewer to read-only Plan mode; disclose that to the user if chosen.
2. Call `create_agent` in the current workspace while **omitting `mode`** so the reviewer inherits your session's active permission mode (e.g., `FullAccess` runs autonomously without stalling on shell permission prompts; only pass `mode: "plan"` when the user explicitly requests interactive Plan mode). Give a focused review prompt instructing the advisor:
   - **Do not edit, create, or delete any files.**
   - Inspect the exact diff, design, or question (prefer individual read-only inspection commands over `&&`-chained shell commands when running under non-`FullAccess` modes).
   - Report concrete correctness bugs, concurrency/security edge cases, missing tests, and unnecessary complexity, with exact file paths and line numbers.
3. End your turn so Orbit wakes you automatically with the reviewer's finish notification — never poll `orbit_agent(status/activity)` in a loop and never guess a wall-clock timeout for the reviewer (use a single `orbit_agent(action="wait", agent_id=...)` only if you explicitly need to block inside the current turn). Critically evaluate the advisor's findings, fix valid issues, and present a concise summary to the user. Leave the finished reviewer unarchived so the user can inspect its review in Overview (Orbit reclaims idle runtimes automatically); reserve `kill` for force-stopping an active runaway turn.
