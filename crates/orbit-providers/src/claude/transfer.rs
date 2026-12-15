//! Claude Code transcript transfer between account slots.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

/// Summary of a Tier-1 Claude Code JSONL session migration across `CLAUDE_CONFIG_DIR` slots.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaudeTransferReport {
    pub session_id: String,
    pub target_jsonl_path: PathBuf,
    pub kept_records: usize,
    pub dropped_empty_envelopes: usize,
    pub reparented_links: usize,
    pub mid_tool_loop: bool,
}

pub fn encode_claude_project_dir_name(cwd: &Path) -> String {
    cwd.to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

fn find_claude_session_file(
    config_dir: &Path,
    session_id: &str,
    expected_cwd: &Path,
) -> Result<PathBuf, String> {
    let projects_dir = config_dir.join("projects");
    let encoded = encode_claude_project_dir_name(expected_cwd);
    let direct = projects_dir
        .join(&encoded)
        .join(format!("{session_id}.jsonl"));
    if direct.is_file() {
        return Ok(direct);
    }
    if let Ok(entries) = std::fs::read_dir(&projects_dir) {
        for entry in entries.filter_map(Result::ok) {
            let candidate = entry.path().join(format!("{session_id}.jsonl"));
            if candidate.is_file() {
                return Ok(candidate);
            }
        }
    }
    Err(format!(
        "source Claude session `{session_id}.jsonl` not found under {}",
        projects_dir.display()
    ))
}

fn strip_claude_thinking_blocks(val: &mut Value) -> bool {
    let Some(content) = val
        .pointer_mut("/message/content")
        .and_then(|v| v.as_array_mut())
    else {
        return false;
    };
    content.retain(|block| {
        let bt = block.get("type").and_then(|v| v.as_str()).unwrap_or("");
        bt != "thinking" && bt != "redacted_thinking"
    });
    content.is_empty()
}

fn resolve_reparented_uuid(
    parent_id: &str,
    reparent_map: &HashMap<String, Option<String>>,
) -> Option<String> {
    let mut current = parent_id.to_string();
    let mut visited = HashSet::new();
    while let Some(next_opt) = reparent_map.get(&current) {
        if !visited.insert(current.clone()) {
            return None;
        }
        let next = next_opt.as_ref()?;
        current = next.clone();
    }
    Some(current)
}

/// Sanitize and transfer a Claude JSONL session from `source_config_dir` to `target_config_dir`:
/// - `C4`: Validates JSONL `cwd` fields match `expected_cwd` (prevents `a_b` vs `a-b` collision).
/// - `C1`: Strips `thinking` / `redacted_thinking` blocks.
/// - `C2`: Drops empty assistant envelopes (`content: []`) & reparents downstream `parentUuid`s.
/// - `C3`: Detects unresolved `tool_use` without matching `tool_result` (`mid_tool_loop = true`).
pub fn transfer_claude_session(
    source_config_dir: &Path,
    target_config_dir: &Path,
    session_id: &str,
    expected_cwd: &Path,
) -> Result<ClaudeTransferReport, String> {
    let src_path = find_claude_session_file(source_config_dir, session_id, expected_cwd)?;
    let raw = std::fs::read_to_string(&src_path)
        .map_err(|e| format!("failed to read source Claude JSONL: {e}"))?;

    let expected_cwd_norm =
        std::fs::canonicalize(expected_cwd).unwrap_or_else(|_| expected_cwd.to_path_buf());
    let mut parsed: Vec<Value> = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if let Some(rec_cwd) = val
            .get("cwd")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
        {
            let rec_path = std::fs::canonicalize(Path::new(rec_cwd))
                .unwrap_or_else(|_| PathBuf::from(rec_cwd));
            if rec_path != expected_cwd_norm && Path::new(rec_cwd) != expected_cwd {
                return Err(format!(
                    "Claude path-encoding collision blocked: session cwd `{rec_cwd}` != expected `{}`",
                    expected_cwd.display()
                ));
            }
        }
        parsed.push(val);
    }

    let mut reparent_map: HashMap<String, Option<String>> = HashMap::new();
    let mut kept: Vec<Value> = Vec::with_capacity(parsed.len());
    let mut dropped_empty_envelopes = 0usize;
    let mut pending_tool_uses: HashSet<String> = HashSet::new();

    for mut rec in parsed {
        let rec_type = rec.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let msg_role = rec
            .pointer("/message/role")
            .and_then(|v| v.as_str())
            .unwrap_or(rec_type);
        if msg_role == "assistant" && strip_claude_thinking_blocks(&mut rec) {
            dropped_empty_envelopes += 1;
            if let Some(uuid) = rec.get("uuid").and_then(|v| v.as_str()) {
                let parent = rec
                    .get("parentUuid")
                    .and_then(|v| v.as_str())
                    .map(ToOwned::to_owned);
                reparent_map.insert(uuid.to_string(), parent);
            }
            continue;
        }

        if let Some(content) = rec.pointer("/message/content").and_then(|v| v.as_array()) {
            for block in content {
                match block.get("type").and_then(|v| v.as_str()).unwrap_or("") {
                    "tool_use" => {
                        if let Some(id) = block.get("id").and_then(|v| v.as_str()) {
                            pending_tool_uses.insert(id.to_string());
                        }
                    }
                    "tool_result" => {
                        if let Some(id) = block.get("tool_use_id").and_then(|v| v.as_str()) {
                            pending_tool_uses.remove(id);
                        }
                    }
                    _ => {}
                }
            }
        }
        kept.push(rec);
    }

    let mut reparented_links = 0usize;
    for rec in &mut kept {
        if let Some(parent_uuid) = rec
            .get("parentUuid")
            .and_then(|v| v.as_str())
            .map(ToOwned::to_owned)
            && reparent_map.contains_key(&parent_uuid)
        {
            match resolve_reparented_uuid(&parent_uuid, &reparent_map) {
                Some(new_parent) => rec["parentUuid"] = json!(new_parent),
                None => rec["parentUuid"] = Value::Null,
            }
            reparented_links += 1;
        }
    }

    let encoded_target_dir = encode_claude_project_dir_name(expected_cwd);
    let target_jsonl_path = target_config_dir
        .join("projects")
        .join(encoded_target_dir)
        .join(format!("{session_id}.jsonl"));
    if let Some(parent) = target_jsonl_path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create target Claude project dir: {e}"))?;
    }
    let tmp_path = target_jsonl_path.with_extension("jsonl.tmp");
    let mut serialized = String::new();
    for rec in &kept {
        let line = serde_json::to_string(rec)
            .map_err(|e| format!("failed to serialize Claude record: {e}"))?;
        serialized.push_str(&line);
        serialized.push('\n');
    }
    std::fs::write(&tmp_path, serialized.as_bytes())
        .map_err(|e| format!("failed to write target Claude tmp: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&tmp_path, &target_jsonl_path)
        .map_err(|e| format!("failed to rename target Claude JSONL: {e}"))?;

    Ok(ClaudeTransferReport {
        session_id: session_id.to_string(),
        target_jsonl_path,
        kept_records: kept.len(),
        dropped_empty_envelopes,
        reparented_links,
        mid_tool_loop: !pending_tool_uses.is_empty(),
    })
}

#[cfg(test)]
mod tests;
