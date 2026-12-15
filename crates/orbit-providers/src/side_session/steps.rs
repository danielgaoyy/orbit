//! Tool labels and step events for side turns.

use std::collections::HashSet;
use std::path::Path;

use orbit_protocol::{SideQuestionStepKind, SideQuestionStepRecord, SideQuestionStepStatus};
use serde_json::Value;
use tokio::sync::mpsc;

use super::SideTurnEvent;

pub fn classify_side_step(
    tool_name: &str,
    input: &Value,
    step_id: String,
    status: SideQuestionStepStatus,
) -> SideQuestionStepRecord {
    let lower = tool_name.trim().to_ascii_lowercase();
    let path = input
        .get("file_path")
        .or_else(|| input.get("path"))
        .or_else(|| input.get("target_file"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    let command = input
        .get("command")
        .or_else(|| input.get("cmd"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    let pattern = input
        .get("pattern")
        .or_else(|| input.get("query"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);

    let (kind, label) = if matches!(
        lower.as_str(),
        "read" | "read_file" | "file_read" | "view_file"
    ) {
        let short = path
            .as_deref()
            .and_then(|p| Path::new(p).file_name().and_then(|n| n.to_str()))
            .unwrap_or("file");
        (SideQuestionStepKind::Read, format!("Read {short}"))
    } else if matches!(
        lower.as_str(),
        "grep" | "grep_search" | "glob" | "find_by_name" | "ls" | "list_dir"
    ) {
        let label = match pattern.as_deref().filter(|s| !s.trim().is_empty()) {
            Some(q) => format!("Search `{}`", truncate_label(q, 48)),
            None => format!("List {}", path.as_deref().unwrap_or("workspace")),
        };
        (SideQuestionStepKind::Search, label)
    } else if matches!(
        lower.as_str(),
        "bash" | "shell" | "run_command" | "commandexecution" | "command_execution"
    ) {
        let label = match command.as_deref().filter(|s| !s.trim().is_empty()) {
            Some(c) => format!("Run `{}`", truncate_label(c, 52)),
            None => "Run read-only command".to_string(),
        };
        (SideQuestionStepKind::Shell, label)
    } else if matches!(
        lower.as_str(),
        "websearch" | "web_search" | "webfetch" | "web_fetch" | "search_web" | "read_url_content"
    ) {
        let label = match pattern
            .as_deref()
            .or_else(|| input.get("url").and_then(Value::as_str))
            .filter(|s| !s.trim().is_empty())
        {
            Some(q) => format!("Web: {}", truncate_label(q, 52)),
            None => "Web lookup".to_string(),
        };
        (SideQuestionStepKind::Web, label)
    } else if lower.starts_with("mcp__") {
        let short = tool_name
            .strip_prefix("mcp__orbit__")
            .unwrap_or(tool_name)
            .replace('_', " ");
        (SideQuestionStepKind::Mcp, format!("Orbit {short}"))
    } else {
        (SideQuestionStepKind::Tool, tool_name.to_string())
    };

    SideQuestionStepRecord {
        step_id,
        kind,
        label,
        path,
        command,
        detail: pattern,
        status,
    }
}

fn truncate_label(raw: &str, max_chars: usize) -> String {
    let single: String = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if single.chars().count() <= max_chars {
        return single;
    }
    let mut out: String = single.chars().take(max_chars).collect();
    out.push('…');
    out
}

/// ACP and Codex supply the current details with each event. Only the ID
/// is needed to distinguish a new step from an update and count unique steps.
pub(super) fn upsert_side_step(
    seen: &mut HashSet<String>,
    step: SideQuestionStepRecord,
    force_update: bool,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
) {
    let first = seen.insert(step.step_id.clone());
    let ev = if first && !force_update {
        SideTurnEvent::StepStarted(step)
    } else {
        SideTurnEvent::StepUpdated(step)
    };
    let _ = event_tx.send(ev);
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn step_events_keep_latest_details_and_count_unique_ids() {
        let (tx, mut rx) = mpsc::unbounded_channel();
        let mut seen = HashSet::new();
        let running = classify_side_step(
            "read",
            &json!({"path": "src/lib.rs"}),
            "s1".into(),
            SideQuestionStepStatus::Running,
        );
        upsert_side_step(&mut seen, running.clone(), false, &tx);
        assert!(matches!(rx.try_recv(), Ok(SideTurnEvent::StepStarted(step)) if step == running));

        let mut done = classify_side_step(
            "read",
            &json!({"path": "src/main.rs"}),
            "s1".into(),
            SideQuestionStepStatus::Completed,
        );
        upsert_side_step(&mut seen, done.clone(), false, &tx);
        assert!(matches!(rx.try_recv(), Ok(SideTurnEvent::StepUpdated(step)) if step == done));
        assert_eq!(seen.len(), 1);

        // A Codex completion may arrive without a start. It still counts as a step.
        done.step_id = "s2".into();
        upsert_side_step(&mut seen, done.clone(), true, &tx);
        assert!(matches!(rx.try_recv(), Ok(SideTurnEvent::StepUpdated(step)) if step == done));
        assert_eq!(seen.len(), 2);
    }
}
