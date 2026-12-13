---
title: Code, /btw, Git Rewind & Orbit Patrol
description: Edit workspace files with CodeMirror 6, LSP, and FIM ghost text, ask parallel read-only /btw side questions, rewind agent changes to any turn, resolve 3-way Git conflicts, and run Two-Stage Orbit Patrol PR reviews.
---

Orchestrating agents is only half of software engineering; **verifying, editing, asking side questions, rewinding, and landing changes cleanly** is where production quality is won. Orbit builds the full code and review loop directly beside the conversation stage.

## CodeMirror 6 + LSP + FIM Edit Prediction

Open any local or remote workspace file in the right Side Panel (`⌘P` / `Ctrl+P` Quick Open or clicking any path in the timeline):

- **Instant Rust-assisted preview**: Uses bounded 250-line Rust prefix syntax highlighting, hover/pointerdown intent prefetch, ETag-verified chunked loading for multi-megabyte files, and a stale-while-revalidate file cache so remote files feel instantaneous.
- **First-class Language Server Protocol (LSP)**: Query workspace symbols, hover types, jump to definition, inspect references, view inline diagnostics, trigger code actions, and execute safe cross-file renames over the remote host's language servers.
- **FIM (Fill-in-the-Middle) Ghost Text**: Low-latency inline edit predictions appear directly inside CodeMirror 6 as translucent ghost text — accept with `Tab` or dismiss with `Esc`, with zero popup clutter.

## Warm Read-Only `/btw` Side Questions

Need to inspect an API, check a git blame, or verify a design assumption without derailing your main agent's active turn or polluting its context window?

- Type `/btw` (or `/btw <question>`) in the composer — or click **Ask /btw** directly from a file selection, Git diff hunk, or failed tool step.
- Orbit opens a dedicated read-only **Side Question** tab backed by a warm, OS-sandboxed worker that inherits your conversation's prompt cache without modifying workspace files.
- When a side investigation turns into real work, send the answer back to the main chat or click **Promote to Session** (in the same directory or a fresh Git worktree) in one click.

## Interactive Conversation & File Rewind

When an agent takes a wrong architectural turn, you never have to untangle partial edits manually:

- Invoke **Rewind** on any prior turn in the timeline (with a preview of affected files first).
- Orbit restores both the **conversation checkpoint** and the **exact workspace files modified after that turn**, bringing your original prompt back into the composer so you can steer cleanly in a better direction.
- Want to explore two approaches simultaneously instead of discarding the current attempt? Use **Fork to Worktree** (`orbit fork --worktree`) to branch the conversation and repository state into an isolated Git worktree at any point.

## Full Git Write Loop & Worktree Handoff

Press `⌘D` (`Ctrl+D`) to toggle the unified **Review** tab, supporting both **Working Tree** and **Session Turns** diff scopes:

- **Hunk-level precision**: Stage, unstage, or discard individual diff hunks or whole files; leave line-anchored review comments and send them back to the active agent in one click.
- **Stash, Rebase & 3-Way Conflict Resolver**: Manage Git stashes, monitor or abort/continue rebases, and resolve merge/rebase conflicts visually block-by-block without dropping into raw conflict markers.
- **Bidirectional Worktree Handoff**: Safely transfer finished work between isolated agent worktrees and your main checkout with automatic backup refs and conflict-aware `dry_run` / `apply` / `move` modes.
- **Commit, Push & PR Checks**: Generate deterministic or AI-assisted commit messages, push branches, open pull requests, and inspect live GitHub CI check status directly above the diff.

## Two-Stage Orbit Patrol PR Review

Before merging changes produced by multiple parallel agents, run **Orbit Patrol** (`orbit review-pr` or from Desktop) for structured, high-signal verification:

1. **Stage 1 — Automated Sweep & Invariant Triage**: Compares immutable commits from their merge base, scanning changed hunks, LSP diagnostics, test results, and workspace rules (`AGENTS.md` / path rules) to surface potential regressions and security boundary violations.
2. **Stage 2 — Deep Verification & Actionable Review**: Re-checks candidate findings against surrounding code and runtime invariants to eliminate noisy false positives, posting concise, line-anchored fix recommendations or handing confirmed items straight to a specialist subagent to patch.
