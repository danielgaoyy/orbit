//! Tool step descriptors, thinking headline extraction, and work-summary bucketing.

use std::collections::HashMap;

use orbit_protocol::{ToolCallDetail, ToolCallStatus};

use super::insights::{
    PlanTool, contains_word, format_server_title, humanize_identifier, lowercase_clause_lead,
    plan_action_label, push_unique, starts_with_ignore_ascii_case, strip_markdown_line_prefix,
    strip_markdown_links,
};
use super::turns::{build_live_step_status, summarize_single_tool_call};
use super::{
    ToolIconKind, ToolStepDescriptorView, ToolStepKind, TurnWorkCountsView, WorkSummaryClauseKind,
    WorkSummaryClauseView, WorkSummaryResultView,
};
use crate::render::DiffFileView;
use crate::viewmodel::TimelineItemView;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedGenericToolName {
    pub server_name: Option<String>,
    pub action_label: String,
    pub display_label: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SearchSubkind {
    Web,
    Glob,
    Grep,
}

pub fn timeline_item_seq(item: &TimelineItemView) -> u64 {
    match item {
        TimelineItemView::UserPrompt { seq, .. }
        | TimelineItemView::AgentMessage { seq, .. }
        | TimelineItemView::AssistantThinking { seq, .. }
        | TimelineItemView::AssistantMessage { seq, .. }
        | TimelineItemView::ToolCall { seq, .. }
        | TimelineItemView::PermissionRequest { seq, .. }
        | TimelineItemView::QuestionRequest { seq, .. }
        | TimelineItemView::Notice { seq, .. } => *seq,
    }
}

/// Returns a rendering key that stays invariant as a coalesced streaming item's `seq` advances.
pub fn stable_timeline_item_key(item: &TimelineItemView) -> String {
    match item {
        TimelineItemView::UserPrompt {
            message_id, seq, ..
        } => {
            if !message_id.is_empty() {
                format!("prompt-{message_id}")
            } else {
                format!("prompt-seq-{seq}")
            }
        }
        TimelineItemView::AgentMessage {
            message_id, seq, ..
        } => {
            if !message_id.is_empty() {
                format!("am-{message_id}")
            } else {
                format!("am-seq-{seq}")
            }
        }
        TimelineItemView::AssistantThinking { item_id, seq, .. } => {
            if !item_id.is_empty() {
                format!("think-{item_id}")
            } else {
                format!("think-seq-{seq}")
            }
        }
        TimelineItemView::AssistantMessage { item_id, seq, .. } => {
            if !item_id.is_empty() {
                format!("msg-{item_id}")
            } else {
                format!("msg-seq-{seq}")
            }
        }
        TimelineItemView::ToolCall { call_id, seq, .. } => {
            if !call_id.is_empty() {
                format!("tool-{call_id}")
            } else {
                format!("tool-seq-{seq}")
            }
        }
        TimelineItemView::PermissionRequest {
            request_id, seq, ..
        } => {
            if !request_id.is_empty() {
                format!("perm-{request_id}")
            } else {
                format!("perm-seq-{seq}")
            }
        }
        TimelineItemView::QuestionRequest {
            request_id, seq, ..
        } => {
            if !request_id.is_empty() {
                format!("q-{request_id}")
            } else {
                format!("q-seq-{seq}")
            }
        }
        TimelineItemView::Notice { seq, .. } => format!("notice-{seq}"),
    }
}

pub fn timeline_item_timestamp_ms(item: &TimelineItemView) -> Option<i64> {
    let raw = match item {
        TimelineItemView::UserPrompt { timestamp_ms, .. }
        | TimelineItemView::AgentMessage { timestamp_ms, .. }
        | TimelineItemView::AssistantThinking { timestamp_ms, .. }
        | TimelineItemView::AssistantMessage { timestamp_ms, .. }
        | TimelineItemView::ToolCall { timestamp_ms, .. }
        | TimelineItemView::PermissionRequest { timestamp_ms, .. }
        | TimelineItemView::QuestionRequest { timestamp_ms, .. }
        | TimelineItemView::Notice { timestamp_ms, .. } => *timestamp_ms,
    };
    raw.filter(|ts| *ts > 0)
}

pub fn strip_workspace_prefix(file_path: &str, cwd: Option<&str>) -> String {
    if file_path.is_empty() {
        return String::new();
    }
    let Some(raw_cwd) = cwd else {
        return file_path.to_string();
    };
    let clean_cwd = raw_cwd.trim_end_matches('/');
    if !clean_cwd.is_empty()
        && clean_cwd != "~"
        && let Some(rest) = file_path.strip_prefix(clean_cwd)
        && let Some(rel) = rest.strip_prefix('/')
    {
        return rel.to_string();
    }
    if raw_cwd.contains('\\')
        || file_path.contains('\\')
        || crate::sidebar::is_windows_style_path(raw_cwd)
        || crate::sidebar::is_windows_style_path(file_path)
    {
        let norm_cwd = crate::sidebar::normalize_project_path(raw_cwd);
        let norm_file = if crate::sidebar::is_windows_style_path(file_path) {
            crate::viewmodel::normalize_cwd_trim(file_path)
        } else {
            crate::viewmodel::collapse_forward_slashes(&file_path.replace('\\', "/"))
                .trim_end_matches('/')
                .to_string()
        };
        if !norm_cwd.is_empty() && norm_cwd != "~" && norm_cwd != "/" && norm_cwd != "//" {
            let trimmed_cwd = norm_cwd.trim_end_matches('/');
            if !trimmed_cwd.is_empty()
                && let Some(rest) = norm_file.strip_prefix(trimmed_cwd)
                && let Some(rel) = rest.strip_prefix('/')
            {
                return rel.to_string();
            }
        }
        if crate::sidebar::is_windows_style_path(raw_cwd)
            || crate::sidebar::is_windows_style_path(file_path)
        {
            return norm_file;
        }
    }
    file_path.to_string()
}

pub fn basename_of_path(file_path: &str) -> String {
    if file_path.is_empty() {
        return String::new();
    }
    let trimmed = file_path.trim_end_matches(['/', '\\']);
    trimmed
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(trimmed)
        .to_string()
}

pub fn format_duration_compact(duration_ms: i64) -> String {
    let total_seconds = ((duration_ms as f64) / 1000.0).round().max(1.0) as i64;
    if total_seconds < 60 {
        return format!("{total_seconds}s");
    }
    let minutes = total_seconds / 60;
    let seconds = total_seconds % 60;
    if minutes >= 60 {
        let hours = minutes / 60;
        let rem_min = minutes % 60;
        if rem_min > 0 {
            format!("{hours}h {rem_min}m")
        } else {
            format!("{hours}h")
        }
    } else if seconds > 0 {
        format!("{minutes}m {seconds}s")
    } else {
        format!("{minutes}m")
    }
}

pub fn format_thought_summary_label(duration_ms: Option<i64>, thought_count: u32) -> String {
    if let Some(ms) = duration_ms {
        let rounded_sec = ((ms as f64) / 1000.0).round() as i64;
        if rounded_sec >= 1 {
            return format!("Thought for {}", format_duration_compact(ms));
        }
    }
    if thought_count > 1 {
        "Thought process".to_string()
    } else {
        "Thought about it".to_string()
    }
}

pub fn extract_thinking_headline(raw_text: &str, prefer_latest: bool) -> String {
    if raw_text.is_empty() {
        return String::new();
    }
    let mut cleaned_lines: Vec<String> = Vec::new();
    let mut in_fence = false;

    for raw_line in raw_text.lines() {
        let trimmed = raw_line.trim();
        if trimmed.starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence || trimmed.is_empty() {
            continue;
        }

        let mut plain = strip_markdown_line_prefix(trimmed);
        plain = strip_markdown_links(&plain);
        plain = plain
            .chars()
            .filter(|c| !matches!(c, '*' | '_' | '`' | '~'))
            .collect::<String>();
        let collapsed = plain.split_whitespace().collect::<Vec<_>>().join(" ");
        if !collapsed.is_empty() {
            cleaned_lines.push(collapsed);
            if !prefer_latest {
                break;
            }
        }
    }

    let chosen = if prefer_latest {
        cleaned_lines.last().cloned().unwrap_or_default()
    } else {
        cleaned_lines.into_iter().next().unwrap_or_default()
    };

    if chosen.chars().count() > 88 {
        let truncated: String = chosen.chars().take(87).collect();
        format!("{truncated}…")
    } else {
        chosen
    }
}

pub fn parse_generic_tool_name(raw_name: &str) -> ParsedGenericToolName {
    let trimmed = raw_name.trim();
    if trimmed.is_empty() {
        return ParsedGenericToolName {
            server_name: None,
            action_label: "tool".to_string(),
            display_label: "Tool".to_string(),
        };
    }

    if let Some(after_mcp) = trimmed.strip_prefix("mcp__") {
        let parts: Vec<&str> = after_mcp.split("__").filter(|s| !s.is_empty()).collect();
        if parts.len() >= 2 {
            let server_name = format_server_title(parts[0]);
            let action_raw = parts[1..].join(" ");
            let action_label = humanize_identifier(&action_raw).to_lowercase();
            let display_label = format!("{server_name}: {action_label}");
            return ParsedGenericToolName {
                server_name: Some(server_name),
                action_label,
                display_label,
            };
        }
    }

    if let Some(colon_idx) = trimmed.find(':')
        && colon_idx > 0
        && colon_idx < trimmed.len() - 1
    {
        let server_name = format_server_title(&trimmed[..colon_idx]);
        let action_label = humanize_identifier(&trimmed[colon_idx + 1..]).to_lowercase();
        let display_label = format!("{server_name}: {action_label}");
        return ParsedGenericToolName {
            server_name: Some(server_name),
            action_label,
            display_label,
        };
    }

    let humanized = humanize_identifier(trimmed);
    ParsedGenericToolName {
        server_name: None,
        action_label: humanized.to_lowercase(),
        display_label: humanized,
    }
}

pub fn classify_search_tool(query: &str, summary_title: &str) -> SearchSubkind {
    let title_lower = summary_title.trim().to_lowercase();
    let q_trim = query.trim();
    if ["web", "internet", "google", "bing", "url"]
        .iter()
        .any(|w| contains_word(&title_lower, w))
        || starts_with_ignore_ascii_case(q_trim, "http://")
        || starts_with_ignore_ascii_case(q_trim, "https://")
    {
        return SearchSubkind::Web;
    }

    if ["glob", "find files", "file pattern", "list files"]
        .iter()
        .any(|w| contains_word(&title_lower, w))
        || ((q_trim.starts_with("**/") || q_trim.starts_with("*/"))
            && !q_trim.chars().any(char::is_whitespace))
    {
        return SearchSubkind::Glob;
    }

    SearchSubkind::Grep
}

pub fn is_file_create_detail(summary_title: &str, detail: &ToolCallDetail) -> bool {
    let ToolCallDetail::FileEdit { unified_diff, .. } = detail else {
        return false;
    };
    let title_lower = summary_title.trim().to_lowercase();
    for kw in ["create", "created", "write", "wrote"] {
        if let Some(rest) = title_lower.strip_prefix(kw)
            && (rest.is_empty()
                || rest
                    .chars()
                    .next()
                    .is_some_and(|c| !c.is_alphanumeric() && c != '_'))
        {
            return true;
        }
    }
    if let Some(diff) = unified_diff {
        for line in diff.lines() {
            if let Some(after) = line.strip_prefix("---") {
                let trimmed = after.trim_start();
                if trimmed != after && trimmed.starts_with("/dev/null") {
                    return true;
                }
            }
        }
    }
    false
}

pub fn describe_tool_detail(
    status: ToolCallStatus,
    summary_title: &str,
    detail: &ToolCallDetail,
    diff_files: &[DiffFileView],
    cwd: Option<&str>,
) -> ToolStepDescriptorView {
    let is_running = status == ToolCallStatus::Running;
    let is_failed = status == ToolCallStatus::Failed;
    let is_denied = status == ToolCallStatus::Denied;

    let additions: u32 = diff_files.iter().map(|f| f.additions).sum();
    let deletions: u32 = diff_files.iter().map(|f| f.deletions).sum();
    let has_first_diff_lines = diff_files.first().is_some_and(|f| !f.lines.is_empty());

    match detail {
        ToolCallDetail::FileRead {
            path,
            start_line,
            end_line,
        } => {
            let rel_raw = strip_workspace_prefix(path, cwd);
            let target = if rel_raw.is_empty() {
                "file".to_string()
            } else {
                rel_raw
            };
            let secondary_meta = match (start_line, end_line) {
                (Some(s), Some(e)) if *s > 0 && *e > 0 => Some(format!("L{s}–{e}")),
                (Some(s), _) if *s > 0 => Some(format!("from L{s}")),
                _ => None,
            };
            let verb = if is_denied {
                "Declined read"
            } else if is_failed {
                "Couldn’t read"
            } else if is_running {
                "Reading"
            } else {
                "Read"
            };
            ToolStepDescriptorView {
                kind: ToolStepKind::FileRead,
                icon_kind: ToolIconKind::FileRead,
                verb_key: "file_read".to_string(),
                verb: verb.to_string(),
                target,
                secondary_meta,
                open_path: if path.is_empty() {
                    None
                } else {
                    Some(path.clone())
                },
                additions,
                deletions,
                exit_code: None,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: false,
            }
        }
        ToolCallDetail::FileEdit { path, unified_diff } => {
            let is_create = is_file_create_detail(summary_title, detail);
            let rel_raw = strip_workspace_prefix(path, cwd);
            let target = if rel_raw.is_empty() {
                "file".to_string()
            } else {
                rel_raw
            };
            let verb = if is_denied {
                "Declined edit"
            } else if is_failed {
                if is_create {
                    "Failed to create"
                } else {
                    "Failed to edit"
                }
            } else if is_running {
                if is_create { "Creating" } else { "Editing" }
            } else if is_create {
                "Created"
            } else {
                "Edited"
            };
            ToolStepDescriptorView {
                kind: if is_create {
                    ToolStepKind::FileCreate
                } else {
                    ToolStepKind::FileEdit
                },
                icon_kind: if is_create {
                    ToolIconKind::FileCreate
                } else {
                    ToolIconKind::FileEdit
                },
                verb_key: if is_create {
                    "file_create".to_string()
                } else {
                    "file_edit".to_string()
                },
                verb: verb.to_string(),
                target,
                secondary_meta: None,
                open_path: if path.is_empty() {
                    None
                } else {
                    Some(path.clone())
                },
                additions,
                deletions,
                exit_code: None,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: has_first_diff_lines
                    || unified_diff.as_ref().is_some_and(|u| !u.is_empty()),
            }
        }
        ToolCallDetail::Search { query, scope } => {
            let subkind = classify_search_tool(query, summary_title);
            let verb = match subkind {
                SearchSubkind::Web => {
                    if is_failed {
                        "Failed to search the web"
                    } else if is_running {
                        "Searching the web"
                    } else {
                        "Searched the web"
                    }
                }
                SearchSubkind::Glob => {
                    if is_failed {
                        "Failed to find files"
                    } else if is_running {
                        "Looking for files"
                    } else {
                        "Looked for files"
                    }
                }
                SearchSubkind::Grep => {
                    if is_failed {
                        "Search failed"
                    } else if is_running {
                        "Searching"
                    } else {
                        "Searched"
                    }
                }
            };
            let scope_rel = scope
                .as_deref()
                .map(|s| strip_workspace_prefix(s, cwd))
                .filter(|s| !s.is_empty());
            let search_title_lower = summary_title.trim().to_ascii_lowercase();
            let search_icon = match subkind {
                SearchSubkind::Web => ToolIconKind::Web,
                SearchSubkind::Glob => ToolIconKind::SearchFiles,
                SearchSubkind::Grep => {
                    if search_title_lower.contains("web") || search_title_lower.contains("fetch") {
                        ToolIconKind::Web
                    } else if search_title_lower.contains("glob")
                        || search_title_lower.contains("find_by_name")
                    {
                        ToolIconKind::SearchFiles
                    } else {
                        ToolIconKind::SearchText
                    }
                }
            };
            ToolStepDescriptorView {
                kind: ToolStepKind::Search,
                icon_kind: search_icon,
                verb_key: match subkind {
                    SearchSubkind::Web => "search_web",
                    SearchSubkind::Glob => "search_files",
                    SearchSubkind::Grep => "search_text",
                }
                .to_string(),
                verb: verb.to_string(),
                target: query.clone(),
                secondary_meta: scope_rel.map(|s| format!("in {s}")),
                open_path: None,
                additions,
                deletions,
                exit_code: None,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: false,
            }
        }
        ToolCallDetail::Shell {
            command,
            exit_code,
            output_preview,
            ..
        } => {
            let verb = if is_denied {
                "Stopped running the command"
            } else if is_failed {
                "Command failed"
            } else if is_running {
                "Running"
            } else {
                "Ran"
            };
            ToolStepDescriptorView {
                kind: ToolStepKind::Shell,
                icon_kind: ToolIconKind::Shell,
                verb_key: "shell".to_string(),
                verb: verb.to_string(),
                target: if command.is_empty() {
                    "command".to_string()
                } else {
                    command.clone()
                },
                secondary_meta: None,
                open_path: None,
                additions,
                deletions,
                exit_code: *exit_code,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: !command.is_empty()
                    || output_preview.as_ref().is_some_and(|o| !o.is_empty()),
            }
        }
        ToolCallDetail::Subagent {
            role,
            prompt_preview,
            ..
        } => {
            let verb = if is_denied {
                "Stopped subagent"
            } else if is_failed {
                "Subagent failed"
            } else if is_running {
                "Running subagent"
            } else {
                "Ran subagent"
            };
            ToolStepDescriptorView {
                kind: ToolStepKind::Subagent,
                icon_kind: ToolIconKind::Subagent,
                verb_key: "subagent".to_string(),
                verb: verb.to_string(),
                target: if !role.is_empty() {
                    role.clone()
                } else {
                    prompt_preview.clone()
                },
                secondary_meta: None,
                open_path: None,
                additions,
                deletions,
                exit_code: None,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: !prompt_preview.is_empty(),
            }
        }
        ToolCallDetail::Generic {
            tool_name,
            arguments_json,
        } => {
            if let Some(wait_count) = parse_wait_agents_target_count(tool_name, arguments_json) {
                let verb = if is_denied {
                    "Cancelled subagent wait".to_string()
                } else if is_failed {
                    "Subagent wait failed".to_string()
                } else if is_running {
                    if wait_count <= 1 {
                        "Waiting for subagent".to_string()
                    } else {
                        format!("Waiting for {wait_count} subagents")
                    }
                } else if wait_count <= 1 {
                    "Waited for subagent".to_string()
                } else {
                    format!("Waited for {wait_count} subagents")
                };
                let clean_args = arguments_json.trim();
                let has_non_empty_args =
                    !clean_args.is_empty() && clean_args != "{}" && clean_args != "null";
                return ToolStepDescriptorView {
                    kind: ToolStepKind::Generic,
                    icon_kind: ToolIconKind::Subagent,
                    verb_key: "wait_subagents".to_string(),
                    verb,
                    target: String::new(),
                    secondary_meta: None,
                    open_path: None,
                    additions,
                    deletions,
                    exit_code: None,
                    is_running,
                    is_failed,
                    is_denied,
                    has_expandable_detail: has_non_empty_args,
                };
            }
            let parsed = parse_generic_tool_name(tool_name);
            let raw_title = summary_title.trim();
            let is_plan = PlanTool::named(tool_name).is_some();
            let is_plan_approval = orbit_protocol::is_plan_approval_tool_name(tool_name);
            let target = if !is_plan
                && !is_plan_approval
                && !raw_title.is_empty()
                && !raw_title.eq_ignore_ascii_case(tool_name.trim())
                && !raw_title.eq_ignore_ascii_case(&parsed.display_label)
            {
                raw_title.to_string()
            } else {
                String::new()
            };
            let verb = if is_plan {
                plan_action_label(status).to_owned()
            } else if is_plan_approval {
                match status {
                    ToolCallStatus::Running => "Requested plan approval".to_string(),
                    ToolCallStatus::Completed => "Approved plan".to_string(),
                    ToolCallStatus::Denied => "Plan changes requested".to_string(),
                    ToolCallStatus::Failed => "Plan approval failed".to_string(),
                }
            } else if is_denied {
                format!("Declined {}", parsed.display_label)
            } else if is_failed {
                format!("{} failed", parsed.display_label)
            } else {
                parsed.display_label
            };
            let clean_args = arguments_json.trim();
            let has_non_empty_args =
                !clean_args.is_empty() && clean_args != "{}" && clean_args != "null";
            let lower_tool = tool_name.trim().to_ascii_lowercase();
            let lower_verb = verb.trim().to_ascii_lowercase();
            let icon_kind = if is_plan
                || is_plan_approval
                || lower_tool.contains("todo")
                || lower_tool.contains("plan")
                || lower_tool.contains("update_steps")
                || lower_verb.contains("plan")
                || lower_verb.contains("todo")
            {
                ToolIconKind::Plan
            } else if lower_tool.contains("timer") || lower_tool.contains("schedule") {
                ToolIconKind::Timer
            } else if lower_tool.contains("send_message")
                || lower_tool.contains("message_peer")
                || lower_tool.contains("send_agent_prompt")
            {
                ToolIconKind::Message
            } else if lower_tool.starts_with("mcp_") || lower_tool.contains("mcp") {
                ToolIconKind::Mcp
            } else if lower_tool.contains("web") || lower_tool.contains("fetch") {
                ToolIconKind::Web
            } else {
                ToolIconKind::Generic
            };
            let verb_key = if is_plan {
                "plan"
            } else if is_plan_approval {
                "plan_approval"
            } else if icon_kind == ToolIconKind::Timer {
                "timer"
            } else if icon_kind == ToolIconKind::Message {
                "message"
            } else if icon_kind == ToolIconKind::Mcp {
                "mcp"
            } else if icon_kind == ToolIconKind::Web {
                "web"
            } else {
                "generic"
            };
            ToolStepDescriptorView {
                kind: ToolStepKind::Generic,
                icon_kind,
                verb_key: verb_key.to_string(),
                verb,
                target,
                secondary_meta: None,
                open_path: None,
                additions,
                deletions,
                exit_code: None,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: has_non_empty_args || has_first_diff_lines,
            }
        }
    }
}

fn parse_wait_agents_target_count(tool_name: &str, arguments_json: &str) -> Option<usize> {
    let lower = tool_name.trim().to_ascii_lowercase();
    let is_wait_tool = lower == "wait_agents"
        || lower == "wait_subagents"
        || lower.ends_with("__wait_agents")
        || lower.ends_with("__wait_subagents")
        || lower.ends_with("_wait_agents")
        || lower.ends_with("_wait_subagents")
        || lower.ends_with("/wait_agents")
        || lower.ends_with("/wait_subagents");
    let is_orbit_agent = lower == "orbit_agent"
        || lower.ends_with("__orbit_agent")
        || lower.ends_with("_orbit_agent")
        || lower.ends_with("/orbit_agent");

    let parsed_args = serde_json::from_str::<serde_json::Value>(arguments_json).ok();
    if !is_wait_tool {
        if !is_orbit_agent {
            return None;
        }
        let is_wait_action = parsed_args
            .as_ref()
            .and_then(|v| v.get("action"))
            .and_then(serde_json::Value::as_str)
            .is_some_and(|a| matches!(a.trim().to_ascii_lowercase().as_str(), "wait" | "await"));
        if !is_wait_action {
            return None;
        }
    }

    let array_count = parsed_args
        .as_ref()
        .and_then(|v| v.get("agent_ids"))
        .and_then(serde_json::Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter(|item| item.as_str().is_some_and(|s| !s.trim().is_empty()))
                .count()
        })
        .unwrap_or(0);
    Some(array_count.max(1))
}

pub fn describe_tool_step(
    item: &TimelineItemView,
    cwd: Option<&str>,
) -> Option<ToolStepDescriptorView> {
    match item {
        TimelineItemView::ToolCall {
            status,
            summary_title,
            detail,
            diff_files,
            ..
        } => Some(describe_tool_detail(
            *status,
            summary_title,
            detail,
            diff_files,
            cwd,
        )),
        _ => None,
    }
}

pub fn summarize_work_items(
    items: &[TimelineItemView],
    thought_duration_ms: Option<i64>,
) -> WorkSummaryResultView {
    struct ToolRef<'a> {
        status: ToolCallStatus,
        summary_title: &'a str,
        detail: &'a ToolCallDetail,
    }

    let mut tool_calls: Vec<ToolRef<'_>> = Vec::new();
    let mut thought_count: u32 = 0;
    let mut narration_count: u32 = 0;
    let mut permission_count: u32 = 0;
    let mut question_count: u32 = 0;
    let mut additions: u32 = 0;
    let mut deletions: u32 = 0;

    for it in items {
        match it {
            TimelineItemView::AssistantThinking { .. } => {
                thought_count += 1;
            }
            TimelineItemView::AssistantMessage { text, .. } => {
                if !text.trim().is_empty() {
                    narration_count += 1;
                }
            }
            TimelineItemView::PermissionRequest { .. } => {
                permission_count += 1;
            }
            TimelineItemView::QuestionRequest { .. } => {
                question_count += 1;
            }
            TimelineItemView::ToolCall {
                status,
                summary_title,
                detail,
                diff_files,
                ..
            } => {
                tool_calls.push(ToolRef {
                    status: *status,
                    summary_title,
                    detail,
                });
                for df in diff_files {
                    additions += df.additions;
                    deletions += df.deletions;
                }
            }
            _ => {}
        }
    }

    let mut failed_count: u32 = 0;
    let mut denied_count: u32 = 0;
    let mut trailing_failure_streak: u32 = 0;
    for tc in &tool_calls {
        match tc.status {
            ToolCallStatus::Failed => {
                failed_count += 1;
                trailing_failure_streak += 1;
            }
            ToolCallStatus::Denied => {
                denied_count += 1;
                trailing_failure_streak += 1;
            }
            ToolCallStatus::Completed => {
                trailing_failure_streak = 0;
            }
            ToolCallStatus::Running => {}
        }
    }

    let total_tc = tool_calls.len() as u32;
    let all_failed = total_tc > 0 && failed_count + denied_count == total_tc;
    let unrecovered_failure_count = if all_failed {
        failed_count + denied_count
    } else {
        trailing_failure_streak
    };

    let mut edited_paths: Vec<String> = Vec::new();
    let mut edit_pathless: u32 = 0;
    let mut edit_calls: u32 = 0;

    let mut created_paths: Vec<String> = Vec::new();
    let mut create_pathless: u32 = 0;
    let mut create_calls: u32 = 0;

    let mut read_paths: Vec<String> = Vec::new();
    let mut read_pathless: u32 = 0;
    let mut read_calls: u32 = 0;

    let mut command_count: u32 = 0;
    let mut grep_count: u32 = 0;
    let mut glob_count: u32 = 0;
    let mut web_search_count: u32 = 0;
    let mut subagent_count: u32 = 0;
    let mut mcp_servers: Vec<String> = Vec::new();
    let mut mcp_call_count: u32 = 0;
    let mut plan_call_count = 0;
    let mut last_plan_status = None;
    let mut other_tool_count: u32 = 0;

    let mut first_seen: HashMap<&'static str, usize> = HashMap::new();
    let mut mark_seen = |key: &'static str| {
        let next_order = first_seen.len();
        first_seen.entry(key).or_insert(next_order);
    };

    for tc in &tool_calls {
        match tc.detail {
            ToolCallDetail::FileEdit { path, .. } => {
                if is_file_create_detail(tc.summary_title, tc.detail) {
                    mark_seen("create");
                    create_calls += 1;
                    if !path.is_empty() {
                        push_unique(&mut created_paths, path);
                    } else {
                        create_pathless += 1;
                    }
                } else {
                    mark_seen("edit");
                    edit_calls += 1;
                    if !path.is_empty() {
                        push_unique(&mut edited_paths, path);
                    } else {
                        edit_pathless += 1;
                    }
                }
            }
            ToolCallDetail::FileRead { path, .. } => {
                mark_seen("explore");
                read_calls += 1;
                if !path.is_empty() {
                    push_unique(&mut read_paths, path);
                } else {
                    read_pathless += 1;
                }
            }
            ToolCallDetail::Search { query, .. } => {
                match classify_search_tool(query, tc.summary_title) {
                    SearchSubkind::Web => {
                        mark_seen("search_web");
                        web_search_count += 1;
                    }
                    SearchSubkind::Glob => {
                        mark_seen("explore");
                        glob_count += 1;
                    }
                    SearchSubkind::Grep => {
                        mark_seen("explore");
                        grep_count += 1;
                    }
                }
            }
            ToolCallDetail::Shell { .. } => {
                mark_seen("shell");
                command_count += 1;
            }
            ToolCallDetail::Subagent { .. } => {
                mark_seen("subagent");
                subagent_count += 1;
            }
            ToolCallDetail::Generic { tool_name, .. } => {
                if PlanTool::named(tool_name).is_some() {
                    mark_seen("plan");
                    plan_call_count += 1;
                    last_plan_status = Some(tc.status);
                    continue;
                }
                let parsed = parse_generic_tool_name(tool_name);
                if let Some(server) = parsed.server_name {
                    mark_seen("mcp");
                    mcp_call_count += 1;
                    push_unique(&mut mcp_servers, &server);
                } else {
                    mark_seen("other");
                    other_tool_count += 1;
                }
            }
        }
    }

    let edited_file_count = edited_paths.len() as u32 + edit_pathless;
    let created_file_count = created_paths.len() as u32 + create_pathless;
    let read_file_count = read_paths.len() as u32 + read_pathless;
    let search_count = grep_count + glob_count + web_search_count;
    let mcp_server_count = mcp_servers.len() as u32;
    let action_steps = total_tc;
    let total_steps = action_steps + thought_count + permission_count + question_count;

    let active_tail = items
        .iter()
        .rev()
        .find(|it| {
            matches!(
                it,
                TimelineItemView::ToolCall {
                    status: ToolCallStatus::Running,
                    ..
                }
            )
        })
        .or_else(|| {
            items.iter().rev().find(|it| {
                matches!(
                    it,
                    TimelineItemView::PermissionRequest {
                        resolved_decision: None,
                        ..
                    } | TimelineItemView::QuestionRequest {
                        resolved_answers: None,
                        ..
                    }
                )
            })
        })
        .or_else(|| {
            items.iter().rev().find(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall { .. } | TimelineItemView::AssistantThinking { .. }
                )
            })
        })
        .or_else(|| items.last());
    let (live_label, live_detail) = build_live_step_status(active_tail);

    let mut label_includes_failure = false;
    let mut clauses: Vec<WorkSummaryClauseView> = Vec::new();
    let label = if tool_calls.is_empty() {
        if thought_count > 0 {
            let duration_target = thought_duration_ms
                .filter(|&ms| ms >= 1000)
                .map(format_duration_compact);
            clauses.push(WorkSummaryClauseView {
                kind: WorkSummaryClauseKind::Thought,
                count: thought_count,
                target: duration_target,
                failed: false,
            });
            format_thought_summary_label(thought_duration_ms, thought_count)
        } else if question_count > 0 {
            clauses.push(WorkSummaryClauseView {
                kind: WorkSummaryClauseKind::AskedQuestion,
                count: question_count,
                target: None,
                failed: false,
            });
            if question_count == 1 {
                "Asked a question".to_string()
            } else {
                format!("Asked {question_count} questions")
            }
        } else if permission_count > 0 {
            clauses.push(WorkSummaryClauseView {
                kind: WorkSummaryClauseKind::CheckedPermissions,
                count: permission_count,
                target: None,
                failed: false,
            });
            "Checked permissions".to_string()
        } else if narration_count > 0 {
            clauses.push(WorkSummaryClauseView {
                kind: WorkSummaryClauseKind::Notes,
                count: narration_count,
                target: None,
                failed: false,
            });
            if narration_count == 1 {
                "1 note".to_string()
            } else {
                format!("{narration_count} notes")
            }
        } else {
            clauses.push(WorkSummaryClauseView {
                kind: WorkSummaryClauseKind::CompletedSteps,
                count: total_steps.max(1),
                target: None,
                failed: false,
            });
            "Completed steps".to_string()
        }
    } else if tool_calls.len() == 1 {
        let single = &tool_calls[0];
        let (single_label, inc_fail, single_clause) =
            summarize_single_tool_call(single.status, single.summary_title, single.detail);
        label_includes_failure = inc_fail;
        clauses.push(single_clause);
        single_label
    } else if denied_count == total_tc {
        label_includes_failure = true;
        clauses.push(WorkSummaryClauseView {
            kind: WorkSummaryClauseKind::Declined,
            count: denied_count,
            target: None,
            failed: false,
        });
        "You declined".to_string()
    } else {
        struct Bucket {
            label: String,
            clause: WorkSummaryClauseView,
            tier: u8,
            raw_call_count: u32,
            first_order: usize,
        }

        let is_sole_category = first_seen.len() == 1;
        let mut buckets: Vec<Bucket> = Vec::new();

        if edited_file_count > 0 {
            let sole_name = if is_sole_category && edited_paths.len() == 1 {
                basename_of_path(&edited_paths[0])
            } else {
                String::new()
            };
            let lbl = if !sole_name.is_empty() {
                format!("Edited {sole_name}")
            } else if edited_file_count == 1 {
                "Edited a file".to_string()
            } else {
                "Edited files".to_string()
            };
            buckets.push(Bucket {
                label: lbl,
                clause: WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::EditedFiles,
                    count: edited_file_count,
                    target: (!sole_name.is_empty()).then_some(sole_name),
                    failed: false,
                },
                tier: 1,
                raw_call_count: edit_calls,
                first_order: first_seen.get("edit").copied().unwrap_or(0),
            });
        }

        if created_file_count > 0 {
            let sole_name = if is_sole_category && created_paths.len() == 1 {
                basename_of_path(&created_paths[0])
            } else {
                String::new()
            };
            let lbl = if !sole_name.is_empty() {
                format!("Created {sole_name}")
            } else if created_file_count == 1 {
                "Created a file".to_string()
            } else {
                "Created files".to_string()
            };
            buckets.push(Bucket {
                label: lbl,
                clause: WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::CreatedFiles,
                    count: created_file_count,
                    target: (!sole_name.is_empty()).then_some(sole_name),
                    failed: false,
                },
                tier: 1,
                raw_call_count: create_calls,
                first_order: first_seen.get("create").copied().unwrap_or(0),
            });
        }

        if subagent_count > 0 {
            buckets.push(Bucket {
                label: if subagent_count == 1 {
                    "Ran an agent".to_string()
                } else {
                    "Ran agents".to_string()
                },
                clause: WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::RanAgents,
                    count: subagent_count,
                    target: None,
                    failed: false,
                },
                tier: 2,
                raw_call_count: subagent_count,
                first_order: first_seen.get("subagent").copied().unwrap_or(0),
            });
        }

        if mcp_server_count > 0 {
            let first_server = mcp_servers
                .first()
                .map(String::as_str)
                .unwrap_or("connector");
            buckets.push(Bucket {
                label: if mcp_server_count == 1 {
                    format!("Used {first_server} integration")
                } else {
                    "Used integrations".to_string()
                },
                clause: WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::UsedIntegration,
                    count: mcp_server_count,
                    target: (mcp_server_count == 1).then(|| first_server.to_string()),
                    failed: false,
                },
                tier: 2,
                raw_call_count: mcp_call_count,
                first_order: first_seen.get("mcp").copied().unwrap_or(0),
            });
        }

        if read_file_count > 0 || grep_count > 0 || glob_count > 0 {
            let explore_calls = read_calls + grep_count + glob_count;
            let (lbl, clause) = if read_file_count > 0 {
                let sole_name = if is_sole_category
                    && read_paths.len() == 1
                    && grep_count == 0
                    && glob_count == 0
                {
                    basename_of_path(&read_paths[0])
                } else {
                    String::new()
                };
                let lbl = if !sole_name.is_empty() {
                    format!("Read {sole_name}")
                } else if read_file_count == 1 && grep_count == 0 && glob_count == 0 {
                    "Read a file".to_string()
                } else {
                    "Read files".to_string()
                };
                let clause = WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::ReadFiles,
                    count: read_file_count,
                    target: (!sole_name.is_empty()).then_some(sole_name),
                    failed: false,
                };
                (lbl, clause)
            } else if grep_count > 0 {
                (
                    "Searched files".to_string(),
                    WorkSummaryClauseView {
                        kind: WorkSummaryClauseKind::SearchedFiles,
                        count: grep_count,
                        target: None,
                        failed: false,
                    },
                )
            } else {
                (
                    "Looked for files".to_string(),
                    WorkSummaryClauseView {
                        kind: WorkSummaryClauseKind::LookedForFiles,
                        count: glob_count,
                        target: None,
                        failed: false,
                    },
                )
            };
            buckets.push(Bucket {
                label: lbl,
                clause,
                tier: 3,
                raw_call_count: explore_calls,
                first_order: first_seen.get("explore").copied().unwrap_or(0),
            });
        }

        if web_search_count > 0 {
            buckets.push(Bucket {
                label: "Searched the web".to_string(),
                clause: WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::SearchedWeb,
                    count: web_search_count,
                    target: None,
                    failed: false,
                },
                tier: 3,
                raw_call_count: web_search_count,
                first_order: first_seen.get("search_web").copied().unwrap_or(0),
            });
        }

        if command_count > 0 {
            buckets.push(Bucket {
                label: if command_count == 1 {
                    "Ran a command".to_string()
                } else {
                    "Ran commands".to_string()
                },
                clause: WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::RanCommands,
                    count: command_count,
                    target: None,
                    failed: false,
                },
                tier: 4,
                raw_call_count: command_count,
                first_order: first_seen.get("shell").copied().unwrap_or(0),
            });
        }

        if other_tool_count > 0 {
            buckets.push(Bucket {
                label: if other_tool_count == 1 {
                    "Used a tool".to_string()
                } else {
                    "Used tools".to_string()
                },
                clause: WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::UsedTools,
                    count: other_tool_count,
                    target: None,
                    failed: false,
                },
                tier: 4,
                raw_call_count: other_tool_count,
                first_order: first_seen.get("other").copied().unwrap_or(0),
            });
        }

        if let Some(status) = last_plan_status {
            buckets.push(Bucket {
                label: plan_action_label(status).to_owned(),
                clause: WorkSummaryClauseView {
                    kind: WorkSummaryClauseKind::UpdatedPlan,
                    count: plan_call_count,
                    target: None,
                    failed: false,
                },
                tier: 5,
                raw_call_count: plan_call_count,
                first_order: first_seen.get("plan").copied().unwrap_or(0),
            });
        }

        buckets.sort_by(|a, b| {
            a.tier
                .cmp(&b.tier)
                .then_with(|| b.raw_call_count.cmp(&a.raw_call_count))
                .then_with(|| a.first_order.cmp(&b.first_order))
        });

        clauses = buckets.iter().map(|b| b.clause.clone()).collect();

        let formatted = buckets
            .iter()
            .enumerate()
            .map(|(idx, b)| {
                if idx == 0 {
                    b.label.clone()
                } else {
                    lowercase_clause_lead(&b.label)
                }
            })
            .collect::<Vec<_>>()
            .join(", ");

        if !formatted.is_empty() {
            formatted
        } else {
            clauses.push(WorkSummaryClauseView {
                kind: WorkSummaryClauseKind::UsedTools,
                count: total_tc.max(1),
                target: None,
                failed: false,
            });
            "Used tools".to_string()
        }
    };

    WorkSummaryResultView {
        counts: TurnWorkCountsView {
            edited_file_count,
            created_file_count,
            command_count,
            read_file_count,
            search_count,
            subagent_count,
            mcp_server_count,
            other_tool_count,
            thought_count,
            narration_count,
            action_steps,
            total_steps,
            failed_count,
            denied_count,
            unrecovered_failure_count,
            additions,
            deletions,
        },
        clauses,
        label,
        live_label,
        live_detail,
        label_includes_failure,
    }
}
