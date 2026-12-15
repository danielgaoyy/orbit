//! Translate Codex tool items into timeline and approval details.

use orbit_protocol::{ToolCallDetail, ToolCallStatus};
use serde_json::Value;

pub(super) fn build_codex_file_change_detail(changes: &[Value]) -> ToolCallDetail {
    let first_path = changes
        .first()
        .and_then(|c| c.get("path"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("files")
        .to_string();

    let mut sections: Vec<String> = Vec::with_capacity(changes.len());
    for change in changes {
        let path_opt = change
            .get("path")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty());
        let diff_str = change.get("diff").and_then(Value::as_str).unwrap_or("");
        let has_header = diff_str.lines().any(|line| {
            line.starts_with("--- ")
                || line.starts_with("+++ ")
                || line.starts_with("diff --git ")
                || line.starts_with("*** Update File: ")
                || line.starts_with("*** Add File: ")
                || line.starts_with("*** Delete File: ")
        });
        if let Some(p) = path_opt {
            if has_header {
                sections.push(diff_str.to_string());
            } else if diff_str.is_empty() {
                sections.push(format!("--- a/{p}\n+++ b/{p}"));
            } else {
                sections.push(format!("--- a/{p}\n+++ b/{p}\n{diff_str}"));
            }
        } else if !diff_str.is_empty() {
            sections.push(diff_str.to_string());
        }
    }

    let combined_diff = sections.join("\n");
    ToolCallDetail::FileEdit {
        path: first_path,
        unified_diff: if combined_diff.is_empty() {
            None
        } else {
            Some(crate::compact_unified_diff(
                &combined_diff,
                crate::MAX_UNIFIED_DIFF_BYTES,
            ))
        },
    }
}

pub(super) fn codex_file_change_single_concrete_path(detail: &ToolCallDetail) -> bool {
    let ToolCallDetail::FileEdit { path, unified_diff } = detail else {
        return false;
    };
    let trimmed = path.trim();
    if trimmed.is_empty()
        || matches!(
            trimmed.to_ascii_lowercase().as_str(),
            "files" | "workspace files" | "multiple files" | "workspace"
        )
    {
        return false;
    }
    let Some(diff) = unified_diff.as_deref() else {
        return true;
    };
    if diff.contains("[diff truncated")
        || diff.contains("...(truncated")
        || diff.contains("... (truncated")
    {
        return false;
    }
    let mut distinct: Vec<String> = vec![path.clone()];
    for line in diff.lines() {
        let candidate = if let Some(rest) = line.strip_prefix("+++ ") {
            let p = rest.split('\t').next().unwrap_or(rest);
            Some(p.strip_prefix("b/").unwrap_or(p))
        } else if let Some(rest) = line.strip_prefix("--- ") {
            let p = rest.split('\t').next().unwrap_or(rest);
            Some(p.strip_prefix("a/").unwrap_or(p))
        } else if let Some(rest) = line.strip_prefix("rename to ") {
            Some(rest)
        } else {
            line.strip_prefix("rename from ")
        };
        if let Some(p) = candidate
            && !p.is_empty()
            && p != "/dev/null"
            && p != "dev/null"
            && !distinct.iter().any(|existing| existing == p)
        {
            distinct.push(p.to_string());
            if distinct.len() > 1 {
                return false;
            }
        }
    }
    distinct.len() == 1
}

pub(super) fn codex_shell_detail(item: &Value) -> ToolCallDetail {
    let cmd_str = format_codex_cmd(&item["command"]);
    let cwd = item
        .get("cwd")
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned);
    let exit_code = item
        .get("exitCode")
        .and_then(|v| v.as_i64())
        .map(|c| c as i32);
    let out_prev = item
        .get("aggregatedOutput")
        .and_then(|v| v.as_str())
        .map(|s| truncate_str(s, 800));
    ToolCallDetail::Shell {
        command: cmd_str,
        cwd,
        exit_code,
        output_preview: out_prev,
    }
}

pub(super) fn format_codex_cmd(v: &Value) -> String {
    if let Some(s) = v.as_str() {
        return s.to_string();
    }
    if let Some(arr) = v.as_array() {
        let strs: Vec<&str> = arr.iter().filter_map(|x| x.as_str()).collect();
        if strs.len() == 3
            && (strs[0].ends_with("bash") || strs[0].ends_with("sh"))
            && strs[1] == "-lc"
        {
            return strs[2].to_string();
        }
        return strs.join(" ");
    }
    String::new()
}

pub(super) fn map_codex_item_status(raw: Option<&str>, is_completed_notif: bool) -> ToolCallStatus {
    match raw {
        Some("completed") => ToolCallStatus::Completed,
        Some("failed" | "interrupted") => ToolCallStatus::Failed,
        Some("declined") => ToolCallStatus::Denied,
        _ if is_completed_notif => ToolCallStatus::Completed,
        _ => ToolCallStatus::Running,
    }
}

pub(super) fn truncate_str(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        let mut out: String = s.chars().take(max_chars).collect();
        out.push_str("...");
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn codex_file_change_detail_preserves_all_multi_file_paths_and_gates_allow_always() {
        // Multi-file change where raw per-file diffs omit `---`/`+++` headers
        let multi = build_codex_file_change_detail(&[
            json!({ "path": "src/main.rs", "diff": "@@ -1 +1 @@\n-old\n+new" }),
            json!({ "path": ".env", "diff": "@@ -1 +1 @@\n-SECRET=1\n+SECRET=2" }),
        ]);
        match &multi {
            ToolCallDetail::FileEdit { path, unified_diff } => {
                assert_eq!(path, "src/main.rs");
                let diff = unified_diff.as_deref().expect("diff present");
                assert!(diff.contains("+++ b/src/main.rs"), "diff:\n{diff}");
                assert!(diff.contains("+++ b/.env"), "diff:\n{diff}");
            }
            other => panic!("expected FileEdit, got {other:?}"),
        }
        assert!(
            !codex_file_change_single_concrete_path(&multi),
            "multi-file change must NOT advertise allow_always"
        );

        // Single concrete file change IS eligible for allow_always
        let single = build_codex_file_change_detail(&[
            json!({ "path": "src/main.rs", "diff": "@@ -1 +1 @@\n-old\n+new" }),
        ]);
        assert!(codex_file_change_single_concrete_path(&single));

        // Placeholder fallback on cache miss or empty changes is NOT eligible
        let placeholder = ToolCallDetail::FileEdit {
            path: "workspace files".into(),
            unified_diff: None,
        };
        assert!(!codex_file_change_single_concrete_path(&placeholder));
        let empty = build_codex_file_change_detail(&[]);
        assert!(!codex_file_change_single_concrete_path(&empty));
    }
}
