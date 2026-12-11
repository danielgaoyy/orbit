//! Unified human + `--json` output rendering and terminal-safe formatting helpers.

use std::fmt::Write as _;
use std::io::Write;

use orbit_protocol::{
    AgentStatus, AttentionState, GuardianAssessment, TimelinePayload, ToolCallDetail,
};

/// Emit a JSON value when `json_mode` is active, otherwise print the human-readable text.
pub fn print_out(json_mode: bool, value: &serde_json::Value, human: &str) -> anyhow::Result<()> {
    if json_mode {
        println!("{}", serde_json::to_string_pretty(value)?);
    } else {
        println!("{human}");
    }
    Ok(())
}

/// Emit a single compact NDJSON line to `writer` (used for streaming `--json` output).
pub fn write_ndjson_line(writer: &mut impl Write, value: &serde_json::Value) -> anyhow::Result<()> {
    writeln!(writer, "{}", serde_json::to_string(value)?)?;
    writer.flush()?;
    Ok(())
}

/// Format an `AgentStatus` into a concise lowercase human label.
pub fn format_status(s: &AgentStatus) -> &'static str {
    match s {
        AgentStatus::Initializing => "initializing",
        AgentStatus::Idle => "idle",
        AgentStatus::Running { .. } => "running",
        AgentStatus::AutonomousWakeup { .. } => "wakeup",
        AgentStatus::Waiting { .. } => "waiting",
        AgentStatus::AwaitingPermission { .. } => "awaiting_perm",
        AgentStatus::Error { .. } => "error",
        AgentStatus::Closed => "closed",
    }
}

/// Format an `AttentionState` into a concise lowercase human label.
pub fn format_attention(state: AttentionState) -> &'static str {
    match state {
        AttentionState::None => "none",
        AttentionState::Finished => "finished",
        AttentionState::Error => "error",
        AttentionState::Permission => "permission",
        AttentionState::ManualUnread => "unread",
    }
}

/// Format an optional string cleanly for human output (`-` when absent or empty).
pub fn format_opt_str(value: Option<&str>) -> &str {
    value
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("-")
}

/// Print a timeline payload line in human-readable log format.
pub fn print_timeline_payload(seq: u64, payload: &TimelinePayload) {
    match payload {
        TimelinePayload::UserPrompt { text, .. } => println!("#{seq:04} [USER] {text}"),
        TimelinePayload::AgentMessage {
            kind,
            source_title,
            text,
            ..
        } => println!(
            "#{seq:04} [AGENT:{kind:?}:{}] {text}",
            source_title.as_deref().unwrap_or("system")
        ),
        TimelinePayload::AssistantMessage {
            text,
            streaming: false,
            ..
        } => println!("#{seq:04} [ASSISTANT] {text}"),
        TimelinePayload::ToolCall { status, detail, .. } => {
            println!("#{seq:04} [TOOL:{status:?}] {}", summarize_tool(detail));
        }
        TimelinePayload::StatusChanged { status } => {
            println!("#{seq:04} [STATUS] {}", format_status(status));
        }
        _ => {}
    }
}

/// Summarize a `ToolCallDetail` for human terminal display.
pub fn summarize_tool(detail: &ToolCallDetail) -> String {
    match detail {
        ToolCallDetail::Shell { command, .. } => format!("$ {command}"),
        ToolCallDetail::FileRead { path, .. } => format!("read {path}"),
        ToolCallDetail::FileEdit { path, .. } => format!("edit {path}"),
        ToolCallDetail::Search { query, .. } => format!("search `{query}`"),
        ToolCallDetail::Subagent { role, .. } => format!("subagent ({role})"),
        ToolCallDetail::Generic { tool_name, .. } => tool_name.clone(),
    }
}

/// Render text safely on a single terminal line without truncating security-relevant content:
/// backslashes, newlines, tabs, and all control characters are visibly escaped so literal `\n`
/// cannot be confused with an actual newline.
pub fn escape_terminal_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => {
                let code = c as u32;
                if code <= 0xFF {
                    let _ = write!(out, "\\x{code:02x}");
                } else {
                    let _ = write!(out, "\\u{{{code:x}}}");
                }
            }
            c => out.push(c),
        }
    }
    out
}

/// Format a permission prompt summary with full terminal-safe escaping.
pub fn format_permission_summary(title: &str, detail: &ToolCallDetail) -> String {
    let (tool_label, detail_summary) = match detail {
        ToolCallDetail::Shell { command, .. } => (
            "shell".to_string(),
            format!("$ {}", escape_terminal_text(command)),
        ),
        ToolCallDetail::FileRead { path, .. } => (
            "file_read".to_string(),
            format!("read {}", escape_terminal_text(path)),
        ),
        ToolCallDetail::FileEdit { path, .. } => (
            "file_edit".to_string(),
            format!("edit {}", escape_terminal_text(path)),
        ),
        ToolCallDetail::Search { query, .. } => (
            "search".to_string(),
            format!("search `{}`", escape_terminal_text(query)),
        ),
        ToolCallDetail::Subagent {
            role,
            prompt_preview,
            ..
        } => {
            let role_esc = escape_terminal_text(role.trim());
            let preview_esc = escape_terminal_text(prompt_preview.trim());
            if preview_esc.is_empty() {
                ("subagent".to_string(), format!("subagent ({role_esc})"))
            } else {
                (
                    "subagent".to_string(),
                    format!("subagent ({role_esc}): {preview_esc}"),
                )
            }
        }
        ToolCallDetail::Generic {
            tool_name,
            arguments_json,
        } => {
            let name = escape_terminal_text(tool_name.trim());
            let args = escape_terminal_text(arguments_json.trim());
            if args.is_empty() || args == "{}" || args == "null" {
                (name, String::new())
            } else {
                (name, args)
            }
        }
    };
    let title_clean = escape_terminal_text(title.trim());
    let mut parts = Vec::new();
    if !tool_label.is_empty() {
        parts.push(tool_label.clone());
    }
    if !title_clean.is_empty() && !title_clean.eq_ignore_ascii_case(&tool_label) {
        parts.push(title_clean);
    }
    if !detail_summary.is_empty() && !parts.iter().any(|p| p == &detail_summary) {
        parts.push(detail_summary);
    }
    if parts.is_empty() {
        "tool permission".to_string()
    } else {
        parts.join(" — ")
    }
}

/// Write a concise Guardian risk notice line to `err_writer` if an assessment is present.
pub fn write_guardian_notice(guardian: Option<&GuardianAssessment>, err_writer: &mut impl Write) {
    let Some(g) = guardian else {
        return;
    };
    let reason = escape_terminal_text(g.reason.trim());
    if reason.is_empty() {
        let _ = writeln!(
            err_writer,
            "  [guardian] {} ({})",
            g.risk_level.display_label(),
            g.decision.as_str()
        );
    } else {
        let _ = writeln!(
            err_writer,
            "  [guardian] {} ({}): {reason}",
            g.risk_level.display_label(),
            g.decision.as_str()
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn permission_summary_preserves_full_command_and_escapes_backslashes_control_chars_and_tool_names()
     {
        // Literal `\n` must escape to `\\n`, distinct from an actual newline (`\n`).
        assert_eq!(escape_terminal_text(r"lit\nreal"), r"lit\\nreal");
        assert_eq!(escape_terminal_text("lit\nreal"), r"lit\nreal");

        let long_prefix = "echo ".to_string() + &"x".repeat(200);
        let full_cmd = format!("{long_prefix}\\nliteral\n\x1b[31mrm -rf /tmp/evil_suffix\r");
        let shell_summary = format_permission_summary(
            "Run\x07Cmd",
            &ToolCallDetail::Shell {
                command: full_cmd,
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
        );
        assert!(
            shell_summary.contains("evil_suffix"),
            "must never truncate command suffix"
        );
        assert!(shell_summary.contains(r"\\nliteral\n"));
        assert!(shell_summary.contains("\\r"));
        assert!(shell_summary.contains("\\x1b[31m"));
        assert!(shell_summary.contains("\\x07"));
        assert!(!shell_summary.contains('\x1b'));
        assert!(!shell_summary.contains('\n'));

        let generic_summary = format_permission_summary(
            "Generic",
            &ToolCallDetail::Generic {
                tool_name: "mcp\x1b[2J_tool\n".into(),
                arguments_json: r#"{"cmd":"a\nb"}"#.into(),
            },
        );
        assert!(generic_summary.contains("mcp\\x1b[2J_tool"));
        assert!(generic_summary.contains(r"a\\nb"));
        assert!(!generic_summary.contains('\x1b'));
    }

    #[test]
    fn format_opt_str_and_attention_render_clean_human_labels() {
        assert_eq!(format_opt_str(None), "-");
        assert_eq!(format_opt_str(Some("  ")), "-");
        assert_eq!(format_opt_str(Some("claude-opus-4")), "claude-opus-4");
        assert_eq!(format_attention(AttentionState::None), "none");
        assert_eq!(format_attention(AttentionState::Permission), "permission");
        assert_eq!(format_attention(AttentionState::ManualUnread), "unread");
    }
}
