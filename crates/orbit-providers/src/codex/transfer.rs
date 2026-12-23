//! Sanitize and copy a Codex session transcript between account slots.

use std::path::{Path, PathBuf};

use serde_json::{Value, json};

/// Summary of a Tier-1 Codex JSONL rollout migration across `CODEX_HOME` account slots.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodexTransferReport {
    pub thread_id: String,
    pub target_rollout_path: PathBuf,
    pub kept_records: usize,
    pub stripped_reasoning_items: usize,
    pub synthesized_event_msgs: usize,
    /// True when the rollout contains unresolved tool calls or a truncated/corrupted JSONL line.
    pub mid_tool_loop: bool,
}

fn find_codex_rollout_file(root: &Path, thread_id: &str) -> Option<(PathBuf, PathBuf)> {
    let sessions_dir = root.join("sessions");
    let search_root = if sessions_dir.is_dir() {
        sessions_dir
    } else {
        root.to_path_buf()
    };
    let mut stack = vec![search_root.clone()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.filter_map(Result::ok) {
            let p = entry.path();
            if p.is_dir() {
                stack.push(p);
            } else if p.extension().and_then(|e| e.to_str()) == Some("jsonl") {
                let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
                if name.contains(thread_id) {
                    let rel = p
                        .strip_prefix(&search_root)
                        .unwrap_or(p.as_path())
                        .to_path_buf();
                    return Some((p, rel));
                }
                if let Ok(raw) = std::fs::read_to_string(&p)
                    && let Some(first_line) = raw.lines().next()
                    && first_line.contains(thread_id)
                {
                    let rel = p
                        .strip_prefix(&search_root)
                        .unwrap_or(p.as_path())
                        .to_path_buf();
                    return Some((p, rel));
                }
            }
        }
    }
    None
}

fn scrub_codex_value_fields(val: &mut Value) {
    match val {
        Value::Object(map) => {
            let remove_keys: Vec<String> = map
                .keys()
                .filter(|k| *k == "encrypted_content" || k.starts_with("creator_"))
                .cloned()
                .collect();
            for k in remove_keys {
                map.remove(&k);
            }
            for v in map.values_mut() {
                scrub_codex_value_fields(v);
            }
        }
        Value::Array(items) => {
            for item in items {
                scrub_codex_value_fields(item);
            }
        }
        _ => {}
    }
}

fn extract_codex_assistant_text(val: &Value) -> Option<String> {
    let payload = val.get("payload").unwrap_or(val);
    let role = payload.get("role").and_then(|v| v.as_str()).unwrap_or("");
    if role != "assistant" {
        return None;
    }
    let mut parts = Vec::new();
    if let Some(arr) = payload.get("content").and_then(|v| v.as_array()) {
        for block in arr {
            if let Some(t) = block.get("text").and_then(|v| v.as_str()) {
                parts.push(t.to_string());
            }
        }
    }
    if parts.is_empty()
        && let Some(t) = payload.get("text").and_then(|v| v.as_str())
    {
        parts.push(t.to_string());
    }
    (!parts.is_empty()).then(|| parts.join("\n"))
}

/// Sanitize and copy a Codex rollout JSONL from `source_home` to `target_home` (`X1-X4` safe):
/// removes reasoning/`rs_*`/`encrypted_content`/`creator_*`, renumbers `ordinal` contiguously,
/// and pairs missing `event_msg` assistant items so `thread/read` surfaces full conversation turns.
pub fn transfer_codex_rollout(
    source_home: &Path,
    target_home: &Path,
    thread_id: &str,
) -> Result<CodexTransferReport, String> {
    let (src_path, rel_path) = find_codex_rollout_file(source_home, thread_id)
        .ok_or_else(|| format!("source Codex rollout not found for thread `{thread_id}`"))?;
    let raw = std::fs::read_to_string(&src_path)
        .map_err(|e| format!("failed to read source rollout: {e}"))?;

    let mut parsed_records: Vec<Value> = Vec::new();
    let mut existing_event_msgs: std::collections::HashSet<String> =
        std::collections::HashSet::new();
    let mut pending_tool_calls: std::collections::HashSet<String> =
        std::collections::HashSet::new();
    let mut saw_corrupted_line = false;
    let mut stripped_reasoning_items = 0usize;

    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(mut val) = serde_json::from_str::<Value>(trimmed) else {
            saw_corrupted_line = true;
            continue;
        };
        let top_type = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let payload_type = val
            .pointer("/payload/type")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let payload_id = val
            .pointer("/payload/id")
            .and_then(|v| v.as_str())
            .or_else(|| val.get("id").and_then(|v| v.as_str()))
            .unwrap_or("");

        if top_type == "reasoning" || payload_type == "reasoning" || payload_id.starts_with("rs_") {
            stripped_reasoning_items += 1;
            continue;
        }

        let call_id = val
            .pointer("/payload/call_id")
            .and_then(|v| v.as_str())
            .or_else(|| val.get("call_id").and_then(|v| v.as_str()))
            .or_else(|| (!payload_id.is_empty()).then_some(payload_id));
        let eff_kind = if !payload_type.is_empty() {
            payload_type
        } else {
            top_type
        };
        match eff_kind {
            "function_call" | "custom_tool_call" | "local_shell_call" | "mcp_tool_call" => {
                if let Some(cid) = call_id.filter(|s| !s.is_empty()) {
                    pending_tool_calls.insert(cid.to_string());
                }
            }
            "function_call_output"
            | "custom_tool_call_output"
            | "local_shell_call_output"
            | "mcp_tool_call_output" => {
                if let Some(cid) = call_id.filter(|s| !s.is_empty()) {
                    pending_tool_calls.remove(cid);
                }
            }
            _ => {}
        }

        if (top_type == "event_msg" || payload_type == "agent_message")
            && let Some(msg) = val
                .pointer("/payload/message")
                .and_then(|v| v.as_str())
                .or_else(|| val.pointer("/payload/text").and_then(|v| v.as_str()))
        {
            existing_event_msgs.insert(msg.to_string());
        }

        scrub_codex_value_fields(&mut val);
        parsed_records.push(val);
    }

    let mut final_records: Vec<Value> = Vec::with_capacity(parsed_records.len() * 2);
    let mut synthesized_event_msgs = 0usize;
    let mut next_ordinal = 0u64;

    for mut rec in parsed_records {
        let has_ordinal = rec.get("ordinal").is_some();
        if has_ordinal {
            rec["ordinal"] = json!(next_ordinal);
            next_ordinal += 1;
        }
        let assistant_text = extract_codex_assistant_text(&rec);
        let item_id = rec
            .pointer("/payload/id")
            .and_then(|v| v.as_str())
            .map(ToOwned::to_owned);
        final_records.push(rec);

        if let Some(txt) = assistant_text
            && !existing_event_msgs.contains(&txt)
        {
            existing_event_msgs.insert(txt.clone());
            let mut ev = json!({
                "type": "event_msg",
                "payload": {
                    "type": "agent_message",
                    "item_id": item_id.unwrap_or_else(|| format!("msg_{next_ordinal}")),
                    "status": "item_completed",
                    "message": txt,
                }
            });
            if has_ordinal {
                ev["ordinal"] = json!(next_ordinal);
                next_ordinal += 1;
            }
            synthesized_event_msgs += 1;
            final_records.push(ev);
        }
    }

    let target_rollout_path = target_home.join("sessions").join(rel_path);
    if let Some(parent) = target_rollout_path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create target sessions dir: {e}"))?;
    }
    let tmp_path = target_rollout_path.with_extension("jsonl.tmp");
    let mut serialized = String::new();
    for rec in &final_records {
        let line = serde_json::to_string(rec)
            .map_err(|e| format!("failed to serialize codex record: {e}"))?;
        serialized.push_str(&line);
        serialized.push('\n');
    }
    std::fs::write(&tmp_path, serialized.as_bytes())
        .map_err(|e| format!("failed to write target rollout tmp: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&tmp_path, &target_rollout_path)
        .map_err(|e| format!("failed to atomically rename target rollout: {e}"))?;

    Ok(CodexTransferReport {
        thread_id: thread_id.to_string(),
        target_rollout_path,
        kept_records: final_records.len(),
        stripped_reasoning_items,
        synthesized_event_msgs,
        mid_tool_loop: saw_corrupted_line || !pending_tool_calls.is_empty(),
    })
}
