//! Pi tool details for timeline events.

use orbit_protocol::{ToolCallDetail, ToolCallStatus};
use serde_json::Value;

use super::PiActorState;
use crate::driver::DriverEvent;

impl PiActorState {
    pub(super) async fn handle_tool_execution(&mut self, event: &str, val: &Value) {
        if event == "tool_execution_start" {
            self.seg_state.finalize_active_message(&self.evt_tx).await;
            self.seg_state.clear_active_thought();
        }
        let call_id = val
            .get("toolCallId")
            .and_then(Value::as_str)
            .unwrap_or("pi_tool");
        let name = val
            .get("toolName")
            .and_then(Value::as_str)
            .unwrap_or("tool");
        let args = val.get("args");
        let (status, detail) = if event == "tool_execution_end" {
            let status = if val.get("isError").and_then(Value::as_bool) == Some(true) {
                ToolCallStatus::Failed
            } else {
                ToolCallStatus::Completed
            };
            let prev = self.core.tool_cache.complete(call_id);
            (
                status,
                map_pi_tool_detail(name, args, val.get("result"), prev.as_ref()),
            )
        } else {
            let partial = (event == "tool_execution_update")
                .then(|| val.get("partialResult"))
                .flatten();
            let detail = map_pi_tool_detail(name, args, partial, self.core.tool_cache.get(call_id));
            self.core
                .tool_cache
                .insert(call_id.to_owned(), detail.clone());
            (ToolCallStatus::Running, detail)
        };
        let _ = self
            .evt_tx
            .send(DriverEvent::ToolCall {
                call_id: call_id.to_owned(),
                status,
                detail,
                background_task: None,
            })
            .await;
    }
}

fn truncate_preview(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    let mut out: String = text.chars().take(max_chars).collect();
    out.push('…');
    out
}

fn extract_pi_result_text(result: Option<&Value>) -> Option<String> {
    let val = result?;
    if let Some(s) = val.as_str() {
        return (!s.trim().is_empty()).then(|| truncate_preview(s, 800));
    }
    if let Some(arr) = val.get("content").and_then(Value::as_array) {
        let mut combined = String::new();
        for block in arr {
            if let Some(t) = block.get("text").and_then(Value::as_str) {
                if !combined.is_empty() {
                    combined.push('\n');
                }
                combined.push_str(t);
            }
        }
        if !combined.trim().is_empty() {
            return Some(truncate_preview(&combined, 800));
        }
    }
    val.get("output")
        .or_else(|| val.get("stdout"))
        .or_else(|| val.get("text"))
        .or_else(|| val.get("error"))
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(|s| truncate_preview(s, 800))
}

fn map_pi_tool_detail(
    tool_name: &str,
    args: Option<&Value>,
    result: Option<&Value>,
    prev: Option<&ToolCallDetail>,
) -> ToolCallDetail {
    if crate::managed_dispatch::is_launch(tool_name)
        || matches!(prev, Some(ToolCallDetail::Subagent { .. }))
    {
        return crate::managed_dispatch::detail(
            args.unwrap_or(&Value::Null),
            result.unwrap_or(&Value::Null),
            prev,
        );
    }
    let lower = tool_name.trim().to_ascii_lowercase();
    let out_preview = extract_pi_result_text(result);

    if matches!(
        lower.as_str(),
        "bash" | "shell" | "exec" | "run_command" | "command"
    ) {
        let cmd = args
            .and_then(|a| a.get("command").or_else(|| a.get("cmd")))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or_else(|| match prev {
                Some(ToolCallDetail::Shell { command, .. }) => Some(command.clone()),
                _ => None,
            })
            .unwrap_or_else(|| tool_name.to_string());
        let cwd = args
            .and_then(|a| a.get("cwd").or_else(|| a.get("workdir")))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or_else(|| match prev {
                Some(ToolCallDetail::Shell { cwd, .. }) => cwd.clone(),
                _ => None,
            });
        let exit_code = result
            .and_then(|r| {
                r.get("exitCode")
                    .or_else(|| r.get("exit_code"))
                    .or_else(|| r.pointer("/details/exitCode"))
            })
            .and_then(Value::as_i64)
            .and_then(|c| i32::try_from(c).ok());
        let prev_preview = match prev {
            Some(ToolCallDetail::Shell { output_preview, .. }) => output_preview.clone(),
            _ => None,
        };
        return ToolCallDetail::Shell {
            command: cmd,
            cwd,
            exit_code,
            output_preview: out_preview.or(prev_preview),
        };
    }

    if matches!(lower.as_str(), "read" | "read_file" | "view_file" | "cat") {
        let path = args
            .and_then(|a| a.get("path").or_else(|| a.get("file_path")))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or_else(|| match prev {
                Some(ToolCallDetail::FileRead { path, .. }) => Some(path.clone()),
                _ => None,
            })
            .unwrap_or_else(|| tool_name.to_string());
        let start_line = args
            .and_then(|a| a.get("offset").or_else(|| a.get("start_line")))
            .and_then(Value::as_u64)
            .and_then(|n| u32::try_from(n).ok())
            .or(match prev {
                Some(ToolCallDetail::FileRead { start_line, .. }) => *start_line,
                _ => None,
            });
        let end_line = args
            .and_then(|a| a.get("end_line"))
            .and_then(Value::as_u64)
            .and_then(|n| u32::try_from(n).ok())
            .or_else(|| {
                let limit = args
                    .and_then(|a| a.get("limit"))
                    .and_then(Value::as_u64)
                    .and_then(|n| u32::try_from(n).ok())
                    .filter(|&l| l > 0)?;
                let base = start_line.unwrap_or(1);
                Some(base.saturating_add(limit).saturating_sub(1))
            })
            .or(match prev {
                Some(ToolCallDetail::FileRead { end_line, .. }) => *end_line,
                _ => None,
            });
        return ToolCallDetail::FileRead {
            path,
            start_line,
            end_line,
        };
    }

    if matches!(
        lower.as_str(),
        "edit" | "write" | "write_file" | "edit_file" | "patch" | "str_replace"
    ) {
        let path = args
            .and_then(|a| a.get("path").or_else(|| a.get("file_path")))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or_else(|| match prev {
                Some(ToolCallDetail::FileEdit { path, .. }) => Some(path.clone()),
                _ => None,
            })
            .unwrap_or_else(|| tool_name.to_string());

        let diff = result
            .and_then(|r| {
                r.pointer("/details/diff")
                    .or_else(|| r.get("diff"))
                    .and_then(Value::as_str)
            })
            .map(|d| crate::compact_unified_diff(d, crate::MAX_UNIFIED_DIFF_BYTES))
            .or_else(|| {
                let old_t = args
                    .and_then(|a| a.get("oldText").or_else(|| a.get("old_string")))
                    .and_then(Value::as_str);
                let new_t = args
                    .and_then(|a| {
                        a.get("newText")
                            .or_else(|| a.get("new_string"))
                            .or_else(|| a.get("content"))
                    })
                    .and_then(Value::as_str);
                match (old_t, new_t) {
                    (Some(o), Some(n)) => crate::build_compact_unified_diff(&path, o, n),
                    (None, Some(n)) if lower.starts_with("write") => {
                        crate::build_compact_unified_diff(&path, "", n)
                    }
                    _ => None,
                }
            })
            .or_else(|| match prev {
                Some(ToolCallDetail::FileEdit { unified_diff, .. }) => unified_diff.clone(),
                _ => None,
            });

        return ToolCallDetail::FileEdit {
            path,
            unified_diff: diff,
        };
    }

    if matches!(lower.as_str(), "grep" | "find" | "search" | "glob" | "ls") {
        let query = args
            .and_then(|a| {
                a.get("pattern")
                    .or_else(|| a.get("query"))
                    .or_else(|| a.get("glob"))
            })
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or_else(|| match prev {
                Some(ToolCallDetail::Search { query, .. }) => Some(query.clone()),
                _ => None,
            })
            .unwrap_or_else(|| tool_name.to_string());
        let scope = args
            .and_then(|a| a.get("path").or_else(|| a.get("dir")))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned);
        return ToolCallDetail::Search { query, scope };
    }

    if let Some(existing) = prev {
        return existing.clone();
    }

    ToolCallDetail::Generic {
        tool_name: tool_name.to_string(),
        arguments_json: args.map(Value::to_string).unwrap_or_default(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn pi_read_limit_calculates_end_line_and_safe_integer_bounds() {
        let with_offset_limit = map_pi_tool_detail(
            "read",
            Some(&json!({"path": "src/lib.rs", "offset": 100, "limit": 50})),
            None,
            None,
        );
        assert!(matches!(
            with_offset_limit,
            ToolCallDetail::FileRead {
                ref path,
                start_line: Some(100),
                end_line: Some(149),
            } if path == "src/lib.rs"
        ));

        let with_explicit_end = map_pi_tool_detail(
            "read_file",
            Some(&json!({"path": "src/main.rs", "start_line": 10, "end_line": 25})),
            None,
            None,
        );
        assert!(matches!(
            with_explicit_end,
            ToolCallDetail::FileRead {
                start_line: Some(10),
                end_line: Some(25),
                ..
            }
        ));

        let overflow_exit = map_pi_tool_detail(
            "bash",
            Some(&json!({"command": "echo hi"})),
            Some(&json!({"exitCode": 999999999999i64})),
            None,
        );
        assert!(matches!(
            overflow_exit,
            ToolCallDetail::Shell {
                exit_code: None,
                ..
            }
        ));
    }
}
