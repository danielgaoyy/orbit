//! Daemon-authoritative context packet builder and incremental delta synchronizer for `/btw`.
//!
//! Replaces thin client-side tail snippets with full SQLite timeline visibility:
//! - Pins workspace/git/goal headers first, then packs events **newest-first** (never truncating
//!   recent turns!).
//! - Preserves high-signal tool evidence (file edits + compact diff excerpts, file reads, shell
//!   exit codes + output/stderr tails, search queries, subagent dispatches, live streaming text).
//! - Supports **Incremental Main-Thread Delta Sync (`after_seq`)** so warm multi-turn `/btw`
//!   sessions learn what happened on the main thread since their fork point WITHOUT busting KV
//!   Prompt Cache.

use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use orbit_protocol::{
    AgentStatus, AgentWaitingSummary, GoalStatus, ProviderSubagentStatus,
    SideQuestionContextStrategy, SideQuestionEntryRecord, SideQuestionEntryStatus,
    SideQuestionQuote, TimelineEvent, TimelinePayload, ToolCallDetail, ToolCallStatus,
};
use orbit_store::OrbitStore;

pub const MAX_SIDE_FULL_CONTEXT_CHARS: usize = 56_000;
pub const MAX_SIDE_DELTA_CHARS: usize = 14_000;
const MAX_SINGLE_USER_TURN_CHARS: usize = 3_200;
const MAX_SINGLE_ASSISTANT_TURN_CHARS: usize = 4_800;
const MAX_DIFF_SNIPPET_CHARS: usize = 1_200;
const MAX_SHELL_OUTPUT_CHARS: usize = 900;
const MAX_LIVE_CHILD_AGENTS: usize = 16;
const MAX_LIVE_PROVIDER_SUBAGENTS: usize = 16;
const MAX_LIVE_BOARD_CHARS: usize = 1_200;

/// Lightweight workspace git status snapshot captured asynchronously on the host.
#[derive(Debug, Clone, Default)]
pub struct WorkspaceGitBrief {
    pub branch: Option<String>,
    pub dirty_files: Vec<String>,
}

/// Capture concise branch + dirty file list from `cwd` with a strict 1.5s timeout so `/btw`
/// never stalls on slow filesystems or non-git directories.
pub async fn capture_workspace_git_brief(cwd: &Path) -> WorkspaceGitBrief {
    if !cwd.is_dir() {
        return WorkspaceGitBrief::default();
    }
    let fut = async {
        let out = crate::platform::headless_tokio_command("git")
            .args(["status", "--porcelain=v1", "--branch"])
            .current_dir(cwd)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .output()
            .await
            .ok()?;
        if !out.status.success() {
            return None;
        }
        let text = String::from_utf8_lossy(&out.stdout);
        let mut brief = WorkspaceGitBrief::default();
        for (idx, line) in text.lines().enumerate() {
            if idx == 0
                && let Some(rest) = line.strip_prefix("## ")
            {
                let branch = rest.split("...").next().unwrap_or(rest).trim();
                if !branch.is_empty() && branch != "HEAD (no branch)" {
                    brief.branch = Some(branch.to_string());
                }
                continue;
            }
            let trimmed = line.trim();
            if !trimmed.is_empty() && brief.dirty_files.len() < 30 {
                brief.dirty_files.push(trimmed.to_string());
            }
        }
        Some(brief)
    };
    tokio::time::timeout(Duration::from_millis(1500), fut)
        .await
        .ok()
        .flatten()
        .unwrap_or_default()
}

fn format_agent_status_label(status: &AgentStatus) -> &'static str {
    match status {
        AgentStatus::Initializing => "initializing",
        AgentStatus::Idle => "idle",
        AgentStatus::Running { .. } => "running",
        AgentStatus::AutonomousWakeup { .. } => "autonomous_wakeup",
        AgentStatus::Waiting { .. } => "waiting",
        AgentStatus::AwaitingPermission { .. } => "awaiting_permission",
        AgentStatus::Error { .. } => "error",
        AgentStatus::Closed => "closed",
    }
}

fn format_waiting_summary(waiting: Option<&AgentWaitingSummary>) -> String {
    let Some(w) = waiting.filter(|w| !w.is_empty()) else {
        return String::new();
    };
    let mut parts = Vec::new();
    if w.subagents > 0 {
        parts.push(format!("subagents={}", w.subagents));
    }
    if w.background_tasks > 0 {
        parts.push(format!("bg_tasks={}", w.background_tasks));
    }
    if w.goals > 0 {
        parts.push(format!("goals={}", w.goals));
    }
    if w.timers > 0 {
        parts.push(format!("timers={}", w.timers));
    }
    parts.join(", ")
}

fn format_active_goal_line(store: &OrbitStore, agent_id: &str) -> Option<String> {
    let goals = store.list_goal_runs(Some(agent_id)).ok()?;
    let goal = goals
        .into_iter()
        .find(|g| matches!(g.status, GoalStatus::Running | GoalStatus::Paused))?;
    let mut gline = format!(
        "Active /goal ({:?}, iter {}/{}): {}",
        goal.status,
        goal.current_iteration,
        goal.max_iterations,
        truncate_chars_head(&goal.objective, 500)
    );
    if let Some(ref cmd) = goal.verify_command {
        gline.push_str(&format!("\nVerify command: `{cmd}`"));
    }
    Some(gline)
}

/// Build a concise, bounded snapshot of live multi-agent, goal, and Mission Board progress
/// belonging to `agent_id`. Returns an empty string when there is nothing active to report.
pub fn build_live_progress_snapshot(
    store: &OrbitStore,
    agent_id: &str,
    include_parent_status_and_goal: bool,
) -> String {
    let aid = agent_id.trim();
    if aid.is_empty() {
        return String::new();
    }

    let agent = store.get_agent(aid).ok().flatten();
    let mut sections: Vec<String> = Vec::new();

    if include_parent_status_and_goal && let Some(ref ag) = agent {
        let status_label = format_agent_status_label(&ag.status);
        let wait_desc = format_waiting_summary(ag.waiting_on.as_ref());
        let wait_suffix = if wait_desc.is_empty() {
            String::new()
        } else {
            format!(", waiting_on: {wait_desc}")
        };
        sections.push(format!(
            "Parent session: \"{}\" (provider: {}, status: {status_label}, latest_seq: {}{})",
            ag.title,
            ag.provider.display_name(),
            ag.latest_seq,
            wait_suffix
        ));
        if let Some(gline) = format_active_goal_line(store, aid) {
            sections.push(gline);
        }
    }

    if let Ok(mut children) = store.list_child_agents(aid)
        && !children.is_empty()
    {
        children.sort_by_key(|a| std::cmp::Reverse(a.updated_at));
        let total = children.len();
        let mut lines = Vec::new();
        for child in children.into_iter().take(MAX_LIVE_CHILD_AGENTS) {
            let name = child
                .handle
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(child.title.as_str());
            let st_label = format_agent_status_label(&child.status);
            let wait_s = format_waiting_summary(child.waiting_on.as_ref());
            let wait_part = if wait_s.is_empty() {
                String::new()
            } else {
                format!(", wait: {wait_s}")
            };
            let summary_part = child
                .task_summary
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| format!(": {}", truncate_chars_head(s, 160)))
                .unwrap_or_default();
            lines.push(format!(
                "- [{st_label}] `{name}` ({}{wait_part}){summary_part}",
                child.provider.display_name(),
            ));
        }
        let overflow = if total > MAX_LIVE_CHILD_AGENTS {
            format!(" (showing newest {MAX_LIVE_CHILD_AGENTS} of {total})")
        } else {
            String::new()
        };
        sections.push(format!(
            "Orbit child subagents{overflow}:\n{}",
            lines.join("\n")
        ));
    }

    if let Ok(mut subagents) = store.list_provider_subagents(aid)
        && !subagents.is_empty()
    {
        subagents.sort_by_key(|a| std::cmp::Reverse(a.updated_at));
        let total = subagents.len();
        let mut lines = Vec::new();
        for ps in subagents.into_iter().take(MAX_LIVE_PROVIDER_SUBAGENTS) {
            let st_label = match ps.status {
                ProviderSubagentStatus::Running => "running",
                ProviderSubagentStatus::Completed => "completed",
                ProviderSubagentStatus::Failed => "failed",
                ProviderSubagentStatus::Canceled => "canceled",
            };
            let sub = ps
                .subtitle
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| format!(" — {}", truncate_chars_head(s, 120)))
                .unwrap_or_default();
            lines.push(format!(
                "- [{st_label}] {}{sub}",
                truncate_chars_head(ps.title.trim(), 120)
            ));
        }
        let overflow = if total > MAX_LIVE_PROVIDER_SUBAGENTS {
            format!(" (showing newest {MAX_LIVE_PROVIDER_SUBAGENTS} of {total})")
        } else {
            String::new()
        };
        sections.push(format!(
            "Provider subagents{overflow}:\n{}",
            lines.join("\n")
        ));
    }

    if let Some(ref ag) = agent {
        if let Ok(Some(ws)) = store.get_workspace(&ag.workspace_id)
            && let Some(goal) = ws
                .mission_goal
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            sections.push(format!(
                "Workspace mission goal: {}",
                truncate_chars_head(goal, 300)
            ));
        }
        if let Ok(Some(board)) = store.get_workspace_board(&ag.workspace_id)
            && !board.content.trim().is_empty()
        {
            sections.push(format!(
                "Workspace Mission Board (rev {}):\n{}",
                board.revision,
                truncate_chars_head(board.content.trim(), MAX_LIVE_BOARD_CHARS)
            ));
        }
    }

    sections.join("\n\n")
}

/// Build an authoritative, recency-first context packet from Daemon SQLite for `agent_id`.
///
/// When `after_seq == 0`, builds a full session context snapshot up to `MAX_SIDE_FULL_CONTEXT_CHARS`.
/// When `after_seq > 0`, builds a compact incremental delta containing ONLY events strictly newer
/// than `after_seq` (`MAX_SIDE_DELTA_CHARS`) so warm side sessions stay synchronized with main.
pub fn build_daemon_side_context_from_store(
    store: &OrbitStore,
    agent_id: Option<&str>,
    cwd: &str,
    git: &WorkspaceGitBrief,
    after_seq: u64,
) -> (String, u64) {
    let mut header_lines: Vec<String> = Vec::new();
    let display_cwd = if cwd.trim().is_empty() { "~" } else { cwd };
    let branch_suffix = git
        .branch
        .as_deref()
        .map(|b| format!(" (branch: {b})"))
        .unwrap_or_default();

    if after_seq == 0 {
        header_lines.push(format!("Workspace: {display_cwd}{branch_suffix}"));
        if !git.dirty_files.is_empty() {
            header_lines.push(format!(
                "Uncommitted git changes ({}):\n{}",
                git.dirty_files.len(),
                git.dirty_files.join("\n")
            ));
        }
    }

    let Some(aid) = agent_id.map(str::trim).filter(|s| !s.is_empty()) else {
        return (header_lines.join("\n\n"), 0);
    };

    let agent = store.get_agent(aid).ok().flatten();
    let latest_seq = agent.as_ref().map(|a| a.latest_seq).unwrap_or(0);

    if after_seq == 0 {
        if let Some(ref ag) = agent {
            let status_label = if ag.status.is_foreground_busy() {
                "currently running / streaming"
            } else {
                "idle"
            };
            header_lines.push(format!(
                "Active session: \"{}\" (provider: {}, status: {status_label})",
                ag.title,
                ag.provider.display_name()
            ));

            if let Some(gline) = format_active_goal_line(store, aid) {
                header_lines.push(gline);
            }
        }
        let live_progress = build_live_progress_snapshot(store, aid, false);
        if !live_progress.is_empty() {
            header_lines.push(live_progress);
        }
    }

    let (events, _) =
        match store.fetch_timeline_tail_since_budgeted(aid, after_seq, 2_000, usize::MAX) {
            Ok(res) => res,
            Err(_) => return (header_lines.join("\n\n"), latest_seq),
        };

    let observed_max_seq = events
        .iter()
        .map(|e| e.seq)
        .max()
        .unwrap_or(after_seq)
        .max(latest_seq);

    let budget = if after_seq == 0 {
        MAX_SIDE_FULL_CONTEXT_CHARS
    } else {
        MAX_SIDE_DELTA_CHARS
    };

    let header = header_lines.join("\n\n");
    let header_chars = header.chars().count();
    let body_budget = budget.saturating_sub(header_chars + 128);

    let entries = format_timeline_entries_recency_first(&events, cwd, body_budget);
    if entries.is_empty() {
        return (header, observed_max_seq);
    }

    let section_title = if after_seq == 0 {
        "Session history (chronological, most recent turns preserved verbatim):"
    } else {
        "New main-thread activity since last side-question sync:"
    };

    let out = if header.is_empty() {
        format!("{section_title}\n\n{entries}")
    } else {
        format!("{header}\n\n{section_title}\n\n{entries}")
    };
    (out, observed_max_seq)
}

fn format_timeline_entries_recency_first(
    events: &[TimelineEvent],
    cwd: &str,
    budget_chars: usize,
) -> String {
    if events.is_empty() || budget_chars == 0 {
        return String::new();
    }

    let mut rendered: Vec<String> = Vec::with_capacity(events.len().min(256));
    for ev in events {
        if let Some(chunk) = format_single_event(ev, cwd) {
            rendered.push(chunk);
        }
    }
    if rendered.is_empty() {
        return String::new();
    }

    // Pack from newest backward so recent turns and errors are NEVER truncated away.
    let mut kept_rev: Vec<String> = Vec::new();
    let mut used = 0usize;
    let mut dropped_earlier = 0usize;

    for chunk in rendered.into_iter().rev() {
        let len = chunk.chars().count() + 2;
        if used + len <= budget_chars {
            used += len;
            kept_rev.push(chunk);
        } else if kept_rev.is_empty() {
            kept_rev.push(truncate_chars_tail(&chunk, budget_chars));
            dropped_earlier += 1;
        } else {
            dropped_earlier += 1;
        }
    }

    kept_rev.reverse();
    let mut body = kept_rev.join("\n\n");
    if dropped_earlier > 0 {
        body = format!("…({dropped_earlier} earlier events omitted for budget)…\n\n{body}");
    }
    body
}

fn format_single_event(ev: &TimelineEvent, cwd: &str) -> Option<String> {
    match &ev.payload {
        TimelinePayload::UserPrompt { text, badges, .. } => {
            let trimmed = text.trim();
            let body = if !trimmed.is_empty() {
                truncate_chars_head(trimmed, MAX_SINGLE_USER_TURN_CHARS)
            } else if !badges.is_empty() {
                badges
                    .iter()
                    .map(|b| b.label.as_str())
                    .collect::<Vec<_>>()
                    .join(" ")
            } else {
                return None;
            };
            Some(format!("[seq {}] User: {body}", ev.seq))
        }
        TimelinePayload::AssistantMessage {
            text, streaming, ..
        } => {
            let trimmed = text.trim();
            if trimmed.is_empty() {
                return None;
            }
            let tag = if *streaming {
                "Assistant (streaming in progress)"
            } else {
                "Assistant"
            };
            let snippet = truncate_chars_head(trimmed, MAX_SINGLE_ASSISTANT_TURN_CHARS);
            Some(format!("[seq {}] {tag}: {snippet}", ev.seq))
        }
        TimelinePayload::ToolCall { status, detail, .. } => {
            let status_str = match status {
                ToolCallStatus::Running => "running",
                ToolCallStatus::Completed => "ok",
                ToolCallStatus::Failed => "FAILED",
                ToolCallStatus::Denied => "denied",
            };
            match detail {
                ToolCallDetail::FileEdit { path, unified_diff } => {
                    let rel = strip_cwd_prefix(path, cwd);
                    let mut line = format!("[seq {}] Tool Edit `{rel}` ({status_str})", ev.seq);
                    if let Some(diff) = unified_diff.as_deref().filter(|d| !d.trim().is_empty()) {
                        line.push('\n');
                        line.push_str(&truncate_chars_head(diff.trim(), MAX_DIFF_SNIPPET_CHARS));
                    }
                    Some(line)
                }
                ToolCallDetail::FileRead {
                    path,
                    start_line,
                    end_line,
                } => {
                    let rel = strip_cwd_prefix(path, cwd);
                    let range = match (start_line, end_line) {
                        (Some(s), Some(e)) => format!(":{s}-{e}"),
                        (Some(s), None) => format!(":{s}+"),
                        _ => String::new(),
                    };
                    Some(format!(
                        "[seq {}] Tool Read `{rel}{range}` ({status_str})",
                        ev.seq
                    ))
                }
                ToolCallDetail::Shell {
                    command,
                    exit_code,
                    output_preview,
                    ..
                } => {
                    let cmd = truncate_chars_head(command.trim(), 240);
                    let exit = exit_code.map(|c| format!(" exit={c}")).unwrap_or_default();
                    let mut line =
                        format!("[seq {}] Tool Shell `{cmd}` ({status_str}{exit})", ev.seq);
                    if let Some(out) = output_preview.as_deref().filter(|s| !s.trim().is_empty()) {
                        line.push_str("\nOutput tail:\n");
                        line.push_str(&truncate_chars_tail(out.trim(), MAX_SHELL_OUTPUT_CHARS));
                    }
                    Some(line)
                }
                ToolCallDetail::Search { query, scope } => {
                    let scope_s = scope
                        .as_deref()
                        .map(|s| format!(" in `{}`", strip_cwd_prefix(s, cwd)))
                        .unwrap_or_default();
                    Some(format!(
                        "[seq {}] Tool Search `{}`{scope_s} ({status_str})",
                        ev.seq,
                        truncate_chars_head(query, 160)
                    ))
                }
                ToolCallDetail::Subagent {
                    role,
                    prompt_preview,
                    ..
                } => Some(format!(
                    "[seq {}] Subagent [{role}] ({status_str}): {}",
                    ev.seq,
                    truncate_chars_head(prompt_preview.trim(), 240)
                )),
                ToolCallDetail::Generic {
                    tool_name,
                    arguments_json,
                } => {
                    if orbit_protocol::is_placeholder_generic_tool_detail(detail) {
                        return None;
                    }
                    Some(format!(
                        "[seq {}] Tool `{tool_name}` ({status_str}) {}",
                        ev.seq,
                        truncate_chars_head(arguments_json.trim(), 240)
                    ))
                }
            }
        }
        TimelinePayload::Notice { level, message } => {
            let trimmed = message.trim();
            if trimmed.is_empty() || level.eq_ignore_ascii_case("debug") {
                return None;
            }
            Some(format!(
                "[seq {}] Notice ({level}): {}",
                ev.seq,
                truncate_chars_head(trimmed, 400)
            ))
        }
        _ => None,
    }
}

/// Assemble the turn message written into a warm resident `/btw` side worker.
///
/// - Preserves KV Prompt Cache on native forks by putting `/btw` framing strictly inside the
///   user turn message (never mutating system prompts).
/// - On `NativeFork` Turn 1, omits redundant full history and includes ONLY any live main-thread
///   delta that occurred after/during the parent's latest turn.
/// - On follow-up turns (any strategy), injects ONLY `<MAIN_THREAD_UPDATES>` when the parent
///   advanced since `synced_parent_seq`.
#[allow(clippy::too_many_arguments)]
pub fn build_warm_side_turn_prompt(
    question: &str,
    strategy: SideQuestionContextStrategy,
    is_first_turn_on_worker: bool,
    context_block: &str,
    delta_block: &str,
    prior_side_entries: &[SideQuestionEntryRecord],
    quotes: &[SideQuestionQuote],
) -> String {
    let mut out = String::new();

    if is_first_turn_on_worker {
        out.push_str(
            "<orbit_side_question_mode>\n\
             You are answering a side question (/btw) alongside the user's main coding session.\n\
             - Answer directly, accurately, and concisely in Markdown.\n\
             - If the conversation context already has the answer, reply immediately without calling tools.\n\
             - Prefer a few focused, targeted checks over exhaustive sweeps so your answer stays fast and direct.\n\
             - When needed, inspect files, search code, or run read/analysis scripts and tests freely to verify facts.\n\
             - Any filesystem writes inside this side session are isolated and discarded when the side session ends, so the user's workspace stays untouched — never claim you edited or saved changes to the repository, and propose diffs or next steps in your reply instead.\n\
             - Do not ask the user to promote this thread to a full session unless they explicitly ask you to modify code.\n\
             </orbit_side_question_mode>\n",
        );

        if strategy != SideQuestionContextStrategy::NativeFork && !context_block.trim().is_empty() {
            out.push_str("\n<SESSION_CONTEXT>\n");
            out.push_str(context_block.trim());
            out.push_str("\n</SESSION_CONTEXT>\n");
        }

        // If a warm worker was cold-restarted mid-thread, restore prior side Q&A succinctly.
        let completed_prior: Vec<&SideQuestionEntryRecord> = prior_side_entries
            .iter()
            .rev()
            .filter(|e| e.status == SideQuestionEntryStatus::Done && !e.answer.trim().is_empty())
            .take(6)
            .collect();
        if !completed_prior.is_empty() {
            out.push_str("\n<PRIOR_SIDE_THREAD>\n");
            for (idx, entry) in completed_prior.into_iter().rev().enumerate() {
                out.push_str(&format!(
                    "Q{}: {}\nA{}: {}\n\n",
                    idx + 1,
                    truncate_chars_head(entry.question.trim(), 500),
                    idx + 1,
                    truncate_chars_head(entry.answer.trim(), 1_400),
                ));
            }
            out.push_str("</PRIOR_SIDE_THREAD>\n");
        }
    }

    if !delta_block.trim().is_empty() {
        out.push_str("\n<MAIN_THREAD_UPDATES>\n");
        out.push_str(delta_block.trim());
        out.push_str("\n</MAIN_THREAD_UPDATES>\n");
    }

    if !quotes.is_empty() {
        out.push_str("\n<QUOTED_CONTEXT>\n");
        for q in quotes {
            let loc = match (&q.path, q.start_line, q.end_line) {
                (Some(p), Some(s), Some(e)) => format!(" ({p}:{s}-{e})"),
                (Some(p), Some(s), None) => format!(" ({p}:{s})"),
                (Some(p), None, None) => format!(" ({p})"),
                _ => String::new(),
            };
            out.push_str(&format!(
                "### {}{loc}\n{}\n\n",
                q.label.trim(),
                truncate_chars_head(q.content.trim(), 4_000)
            ));
        }
        out.push_str("</QUOTED_CONTEXT>\n");
    }

    out.push_str("\n<SIDE_QUESTION>\n");
    out.push_str(truncate_chars_head(question.trim(), 12_000).as_str());
    out.push_str("\n</SIDE_QUESTION>");
    out
}

/// Build the initial handoff prompt when promoting a `/btw` side thread into a full read-write session.
pub fn build_promotion_initial_prompt(
    entries: &[SideQuestionEntryRecord],
    user_follow_up: Option<&str>,
) -> String {
    let mut out = String::from(
        "Continuing from our read-only `/btw` side exploration (now promoted to a full read-write session):\n\n",
    );
    let recent: Vec<&SideQuestionEntryRecord> = entries
        .iter()
        .rev()
        .filter(|e| !e.question.trim().is_empty())
        .take(8)
        .collect();
    for (idx, entry) in recent.into_iter().rev().enumerate() {
        out.push_str(&format!(
            "### Side Q{}\n{}\n",
            idx + 1,
            truncate_chars_head(entry.question.trim(), 800)
        ));
        if !entry.answer.trim().is_empty() {
            out.push_str(&format!(
                "\n**Findings:**\n{}\n\n",
                truncate_chars_head(entry.answer.trim(), 2_000)
            ));
        }
    }
    if let Some(follow) = user_follow_up.map(str::trim).filter(|s| !s.is_empty()) {
        out.push_str(&format!("### Next Action\n{follow}\n"));
    } else {
        out.push_str(
            "### Next Action\nReview the findings above and wait for my next instruction, or summarize the concrete edit plan ready to execute.\n",
        );
    }
    out
}

fn strip_cwd_prefix<'a>(path: &'a str, cwd: &str) -> &'a str {
    let norm = cwd.trim_end_matches('/');
    if !norm.is_empty()
        && let Some(rest) = path.strip_prefix(norm)
    {
        return rest.trim_start_matches('/');
    }
    path
}

fn truncate_chars_head(input: &str, max_chars: usize) -> String {
    if input.chars().count() <= max_chars {
        return input.to_string();
    }
    let mut out: String = input.chars().take(max_chars).collect();
    out.push('…');
    out
}

fn truncate_chars_tail(input: &str, max_chars: usize) -> String {
    let count = input.chars().count();
    if count <= max_chars {
        return input.to_string();
    }
    let skip = count.saturating_sub(max_chars);
    let mut out = String::from("…");
    out.extend(input.chars().skip(skip));
    out
}

#[cfg(test)]
mod tests {
    use chrono::Utc;
    use orbit_protocol::{
        AgentStatus, AgentSummary, AttentionState, ProviderKind, SessionMode, WorkspaceSetupStatus,
        WorkspaceSummary,
    };

    use super::*;

    #[test]
    fn restored_and_promoted_prompts_keep_recent_eligible_entries_in_order() {
        let entry = |seq, question: String, status| SideQuestionEntryRecord {
            entry_id: format!("sq-{seq}"),
            seq,
            question,
            attachments: Vec::new(),
            quotes: Vec::new(),
            answer: format!("answer-{seq:02}"),
            thinking: None,
            steps: Vec::new(),
            write_blocks: Vec::new(),
            status,
            error: None,
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            provider_label: "Claude Code".into(),
            model: None,
            strategy: SideQuestionContextStrategy::ContextSnapshot,
            synced_parent_seq: 0,
            usage: None,
            created_at_ms: 0,
            updated_at_ms: 0,
        };
        let mut entries: Vec<_> = (1..=10)
            .map(|seq| {
                entry(
                    seq,
                    format!("question-{seq:02}"),
                    SideQuestionEntryStatus::Done,
                )
            })
            .collect();
        entries.push(entry(11, " ".into(), SideQuestionEntryStatus::Streaming));
        entries.push(entry(
            12,
            "pending-question".into(),
            SideQuestionEntryStatus::Streaming,
        ));

        let restored = build_warm_side_turn_prompt(
            "new question",
            SideQuestionContextStrategy::ContextSnapshot,
            true,
            "",
            "",
            &entries,
            &[],
        );
        let restored_questions: Vec<_> = restored
            .lines()
            .filter(|line| line.contains(": question-"))
            .collect();
        assert_eq!(
            restored_questions,
            [
                "Q1: question-05",
                "Q2: question-06",
                "Q3: question-07",
                "Q4: question-08",
                "Q5: question-09",
                "Q6: question-10"
            ]
        );
        assert!(!restored.contains("pending-question"));

        let promoted = build_promotion_initial_prompt(&entries, None);
        let promoted_questions: Vec<_> = promoted
            .lines()
            .filter(|line| line.starts_with("question-") || *line == "pending-question")
            .collect();
        assert_eq!(
            promoted_questions,
            [
                "question-04",
                "question-05",
                "question-06",
                "question-07",
                "question-08",
                "question-09",
                "question-10",
                "pending-question"
            ]
        );
        assert_eq!(promoted.matches("### Side Q").count(), 8);
    }

    #[test]
    fn daemon_context_builder_preserves_newest_turns_and_supports_incremental_delta_sync() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "Repo".into(),
                cwd: "/tmp/repo".into(),
                git_branch: Some("main".into()),
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_1".into(),
                    workspace_id: "ws_1".into(),
                    cwd: "/tmp/repo".into(),
                    title: "Fix cache".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: Some("claude-sonnet-4-6".into()),
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 1,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: Default::default(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: Some(now),
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                },
                None,
            )
            .expect("agent");

        let ev1 = store
            .append_timeline_event(
                "ag_1",
                1,
                Some("t1"),
                TimelinePayload::UserPrompt {
                    message_id: "m1".into(),
                    text: "FIRST_QUESTION_MARKER".into(),
                    badges: Vec::new(),
                },
            )
            .expect("ev1");
        let _ev2 = store
            .append_timeline_event(
                "ag_1",
                1,
                Some("t1"),
                TimelinePayload::ToolCall {
                    call_id: "c1".into(),
                    status: ToolCallStatus::Failed,
                    detail: ToolCallDetail::Shell {
                        command: "cargo test".into(),
                        cwd: None,
                        exit_code: Some(101),
                        output_preview: Some("error[E0425]: cannot find value `foo`".into()),
                    },
                    background_task: None,
                },
            )
            .expect("ev2");
        let ev3 = store
            .append_timeline_event(
                "ag_1",
                1,
                Some("t2"),
                TimelinePayload::AssistantMessage {
                    item_id: "a1".into(),
                    text: "LATEST_ANSWER_MARKER fixed the missing symbol.".into(),
                    streaming: false,
                },
            )
            .expect("ev3");

        let git = WorkspaceGitBrief {
            branch: Some("feat/btw".into()),
            dirty_files: vec!["M crates/orbit-daemon/src/lib.rs".into()],
        };
        let (full_ctx, max_seq) =
            build_daemon_side_context_from_store(&store, Some("ag_1"), "/tmp/repo", &git, 0);
        assert_eq!(max_seq, ev3.seq);
        assert!(full_ctx.contains("feat/btw"));
        assert!(full_ctx.contains("FIRST_QUESTION_MARKER"));
        assert!(full_ctx.contains("error[E0425]"));
        assert!(full_ctx.contains("LATEST_ANSWER_MARKER"));

        // Incremental delta strictly after ev1.seq excludes ev1 and keeps ev2 + ev3.
        let (delta_ctx, delta_seq) =
            build_daemon_side_context_from_store(&store, Some("ag_1"), "/tmp/repo", &git, ev1.seq);
        assert_eq!(delta_seq, ev3.seq);
        assert!(!delta_ctx.contains("FIRST_QUESTION_MARKER"));
        assert!(delta_ctx.contains("error[E0425]"));
        assert!(delta_ctx.contains("LATEST_ANSWER_MARKER"));

        // Fill the row window, then verify both full and delta contexts retain the newest event.
        for i in 0..2_000 {
            store
                .append_timeline_event(
                    "ag_1",
                    1,
                    Some("t2"),
                    TimelinePayload::Notice {
                        level: "debug".into(),
                        message: format!("debug event {i}"),
                    },
                )
                .expect("debug event");
        }
        let newest = store
            .append_timeline_event(
                "ag_1",
                1,
                Some("t3"),
                TimelinePayload::UserPrompt {
                    message_id: "m_newest".into(),
                    text: "NEWEST_AFTER_WINDOW".into(),
                    badges: Vec::new(),
                },
            )
            .expect("newest event");
        for after_seq in [0, ev1.seq, ev3.seq] {
            let (context, synced_seq) = build_daemon_side_context_from_store(
                &store,
                Some("ag_1"),
                "/tmp/repo",
                &git,
                after_seq,
            );
            assert!(context.contains("NEWEST_AFTER_WINDOW"), "after {after_seq}");
            assert!(!context.contains("FIRST_QUESTION_MARKER"));
            assert_eq!(synced_seq, newest.seq);
        }

        let (empty_delta, synced_seq) = build_daemon_side_context_from_store(
            &store,
            Some("ag_1"),
            "/tmp/repo",
            &git,
            newest.seq,
        );
        assert!(empty_delta.is_empty());
        assert_eq!(synced_seq, newest.seq);
    }

    #[test]
    fn live_progress_snapshot_includes_subagents_goal_and_board_and_stays_empty_when_idle() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_live".into(),
                title: "Live Workspace".into(),
                cwd: "/tmp/live".into(),
                git_branch: Some("main".into()),
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");

        let make_agent = |id: &str, parent: Option<&str>, status: AgentStatus| AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_live".into(),
            cwd: "/tmp/live".into(),
            title: format!("Agent {id}"),
            provider: ProviderKind::ClaudeCode,
            model: Some("claude-opus-4-6".into()),
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            status,
            parent_agent_id: parent.map(ToOwned::to_owned),
            parent_host_id: None,
            latest_seq: 12,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: Default::default(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: Some(now),
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        };

        store
            .upsert_agent(&make_agent("ag_parent", None, AgentStatus::Idle), None)
            .expect("parent");
        // Empty when no children, provider subagents, mission goal, or board exist.
        assert!(build_live_progress_snapshot(&store, "ag_parent", false).is_empty());

        let mut child = make_agent(
            "ag_child",
            Some("ag_parent"),
            AgentStatus::Running {
                turn_id: "t_child".into(),
            },
        );
        child.handle = Some("worker-1".into());
        child.task_summary = Some("Running verification suite".into());
        store.upsert_agent(&child, None).expect("child");

        store
            .upsert_provider_subagent(&orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "sub_1".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Explore module graph".into(),
                subtitle: Some("Reading Cargo.toml".into()),
                model: Some("claude-sonnet-4-6".into()),
                status: ProviderSubagentStatus::Running,
                created_at: now,
                updated_at: now,
            })
            .expect("provider subagent");

        store
            .upsert_goal_run(
                &orbit_protocol::GoalRunRecord {
                    goal_id: "goal_1".into(),
                    agent_id: "ag_parent".into(),
                    workspace_id: "ws_live".into(),
                    objective: "Ship full multi-agent progress fix".into(),
                    criteria: Vec::new(),
                    verify_command: Some("cargo test".into()),
                    max_iterations: 5,
                    current_iteration: 2,
                    max_duration_secs: 3600,
                    status: GoalStatus::Running,
                    last_verify_exit_code: None,
                    last_verify_output: None,
                    consecutive_identical_failures: 0,
                    pause_reason: None,
                    paused_by_user: false,
                    active_duration_secs: 45,
                    started_at_ms: 1000,
                    updated_at_ms: 2000,
                    finished_at_ms: None,
                },
                None,
            )
            .expect("goal");

        store
            .upsert_workspace_board(
                "ws_live",
                "## Progress\n- Step 1 completed",
                Some("ag_parent"),
                None,
            )
            .expect("board");

        let git = WorkspaceGitBrief {
            branch: Some("main".into()),
            dirty_files: Vec::new(),
        };
        let (full_ctx, _) =
            build_daemon_side_context_from_store(&store, Some("ag_parent"), "/tmp/live", &git, 0);
        assert!(full_ctx.contains("worker-1"));
        assert!(full_ctx.contains("Running verification suite"));
        assert!(full_ctx.contains("Explore module graph"));
        assert!(full_ctx.contains("Step 1 completed"));
        assert!(full_ctx.contains("Active /goal"));

        let delta_live = build_live_progress_snapshot(&store, "ag_parent", true);
        assert!(delta_live.contains("Parent session:"));
        assert!(delta_live.contains("Active /goal"));
        assert!(delta_live.contains("worker-1"));
        assert!(delta_live.contains("Explore module graph"));
        assert!(delta_live.contains("Step 1 completed"));
    }
}
