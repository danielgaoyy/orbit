//! Unified ACP `session/update`, tool-detail mapper, permission/question handler, and runtime
//! settings control batch starter shared by Generic ACP and all 9 built-in ACP providers.

use std::collections::{HashMap, VecDeque};
use std::path::Path;

use orbit_protocol::{
    AgentStatus, QuestionItem, ReasoningEffort, SessionMode, ToolCallDetail, ToolCallStatus,
};
use orbit_shim::ShimClient;
use serde_json::{Value, json};
use tokio::sync::mpsc;

use crate::attachments::is_path_within_dir;
use crate::driver::{
    ControlCommandOutcome, ControlCommandReceipt, ControlOpWireKind, DriverEvent,
    PendingControlBatch, PlannedControlStep, ResolvedPermissionTracker, SessionRpcRegistry,
    ToolCallCache, submit_planned_control_batch,
};

use super::protocol::{
    AcpConfigOptionMeta, AcpDialect, AcpStreamSegmentState, AcpTurnUsageAccumulator,
    PendingAcpPerm, effort_wire_slug, find_effort_config_option, find_model_config_option,
    has_model_config_option, parse_config_options,
};

pub(crate) enum AcpSettingEffect {
    Mode(SessionMode),
    Model(String),
    Effort(ReasoningEffort),
}

/// Non-blocking, pipe-confirmed, JSON-RPC response-confirmed settings update shared by Generic ACP
/// and all 9 built-in ACP providers (`R36-01` / `R36-02` / `R37-01` / `R37-02`).
#[allow(clippy::too_many_arguments)]
pub(crate) async fn start_acp_runtime_settings(
    dialect: &AcpDialect,
    shim: &ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    session_id: &str,
    available_modes: &[String],
    config_options: &[AcpConfigOptionMeta],
    has_native_models_object: bool,
    next_rpc_id: &mut i64,
    rpc_registry: &mut SessionRpcRegistry,
    mode: &mut SessionMode,
    current_model: &mut Option<String>,
    active_effort: &mut Option<ReasoningEffort>,
    pending_control_batches: &mut HashMap<String, PendingControlBatch<AcpSettingEffect>>,
    new_mode: Option<SessionMode>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    ack: Option<ControlCommandReceipt>,
) {
    let provider_label = dialect.control_provider_label();
    let mut planned: Vec<PlannedControlStep<AcpSettingEffect>> = Vec::new();
    let mut local_only_mode: Option<SessionMode> = None;

    if let Some(md) = new_mode {
        if let Some(wire_mode) =
            crate::resolve_acp_transition_wire_mode_id(mode, &md, available_modes)
        {
            let tv = serde_json::to_string(&md).unwrap_or_else(|_| "\"default\"".to_string());
            planned.push(PlannedControlStep {
                method: "session/set_mode".to_string(),
                target_field: "mode",
                target_value: tv,
                payload_template: json!({
                    "jsonrpc": "2.0",
                    "method": "session/set_mode",
                    "params": { "sessionId": session_id, "modeId": wire_mode },
                })
                .to_string(),
                effect: AcpSettingEffect::Mode(md),
            });
        } else if matches!(mode, SessionMode::Plan)
            && !matches!(md, SessionMode::Plan)
            && !available_modes.is_empty()
        {
            let err = format!(
                "{provider_label} does not advertise a compatible native mode to exit Plan into `{md:?}`"
            );
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "warning".into(),
                    message: err.clone(),
                })
                .await;
            if let Some(tx) = ack {
                tx.send(ControlCommandOutcome::Rejected { error: err });
            }
            return;
        } else {
            local_only_mode = Some(md);
        }
    }

    if let Some(m) = model
        .as_deref()
        .map(str::trim)
        .filter(|s| {
            !s.is_empty()
                && (!dialect.skip_default_auto_model()
                    || (!s.eq_ignore_ascii_case("default") && !s.eq_ignore_ascii_case("auto")))
        })
        .map(ToOwned::to_owned)
    {
        let use_model_config_opt = (!has_native_models_object
            && has_model_config_option(config_options))
            || dialect.prefers_model_config_option();
        if use_model_config_opt {
            let resolved = find_model_config_option(config_options, &m).or_else(|| {
                (dialect.prefers_model_config_option() && config_options.is_empty())
                    .then(|| ("model".to_string(), m.clone()))
            });
            if let Some((opt_id, opt_val)) = resolved {
                planned.push(PlannedControlStep {
                    method: "session/set_config_option".to_string(),
                    target_field: "model",
                    target_value: opt_val.clone(),
                    payload_template: json!({
                        "jsonrpc": "2.0",
                        "method": "session/set_config_option",
                        "params": {
                            "sessionId": session_id,
                            "configId": opt_id,
                            "value": opt_val,
                        },
                    })
                    .to_string(),
                    effect: AcpSettingEffect::Model(opt_val),
                });
            }
        } else {
            planned.push(PlannedControlStep {
                method: "session/set_model".to_string(),
                target_field: "model",
                target_value: m.clone(),
                payload_template: json!({
                    "jsonrpc": "2.0",
                    "method": "session/set_model",
                    "params": { "sessionId": session_id, "modelId": m },
                })
                .to_string(),
                effect: AcpSettingEffect::Model(m),
            });
        }
    }

    if let Some(eff) = effort {
        let resolved = find_effort_config_option(config_options, eff).or_else(|| {
            dialect.fallback_effort_config_id().then(|| {
                (
                    "reasoning_effort".to_string(),
                    effort_wire_slug(eff).to_string(),
                )
            })
        });
        if let Some((opt_id, opt_val)) = resolved {
            let tv = serde_json::to_string(&eff).unwrap_or_default();
            planned.push(PlannedControlStep {
                method: "session/set_config_option".to_string(),
                target_field: "effort",
                target_value: tv,
                payload_template: json!({
                    "jsonrpc": "2.0",
                    "method": "session/set_config_option",
                    "params": {
                        "sessionId": session_id,
                        "configId": opt_id,
                        "value": opt_val,
                    },
                })
                .to_string(),
                effect: AcpSettingEffect::Effort(eff),
            });
        }
    }

    if submit_planned_control_batch(
        provider_label,
        ControlOpWireKind::JsonRpc,
        shim,
        evt_tx,
        next_rpc_id,
        rpc_registry,
        pending_control_batches,
        planned,
        ack,
        local_only_mode.clone(),
        false,
        true,
        |_key, effect| match effect {
            AcpSettingEffect::Mode(md) => {
                *mode = md;
            }
            AcpSettingEffect::Model(m) => {
                *current_model = Some(m);
            }
            AcpSettingEffect::Effort(eff) => {
                *active_effort = Some(eff);
            }
        },
    )
    .await
        && let Some(md) = local_only_mode
    {
        *mode = md;
    }
}

/// Unified ACP `session/update` handler supporting BOTH Generic ACP and all 9 built-in ACP
/// providers, with full `config_option_update` parity and bounded `ToolCallCache` eviction on
/// completion!
#[allow(clippy::too_many_arguments)]
pub(crate) async fn handle_acp_session_update(
    provider_slug: &str,
    is_generic_acp: bool,
    update: &Value,
    mode: &mut SessionMode,
    config_options: &mut Vec<AcpConfigOptionMeta>,
    seg_state: &mut AcpStreamSegmentState,
    tool_cache: &mut ToolCallCache<ToolCallDetail>,
    tool_raw_cache: &mut ToolCallCache<Value>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let Some(kind) = update.get("sessionUpdate").and_then(Value::as_str) else {
        return;
    };
    if kind == "user_message_chunk" {
        return;
    }

    let turn_tag = if seg_state.turn_tag.is_empty() {
        "init".to_string()
    } else {
        seg_state.turn_tag.clone()
    };

    match kind {
        "agent_message_chunk" => {
            let chunk = crate::driver::extract_acp_content_text(update);
            if chunk.is_empty() {
                return;
            }
            seg_state.clear_active_thought();
            let mid = if let Some(explicit) = update
                .get("messageId")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                let explicit_id =
                    crate::driver::format_acp_explicit_message_id(&turn_tag, explicit);
                if !is_generic_acp
                    && seg_state.active_msg_id.as_deref() != Some(explicit_id.as_str())
                {
                    seg_state.finalize_active_message(evt_tx).await;
                    seg_state.active_msg_id = Some(explicit_id.clone());
                }
                explicit_id
            } else if let Some(ref cur) = seg_state.active_msg_id {
                cur.clone()
            } else {
                seg_state.step_seq += 1;
                let id = crate::driver::format_acp_implicit_message_id(
                    provider_slug,
                    &turn_tag,
                    seg_state.step_seq,
                );
                seg_state.active_msg_id = Some(id.clone());
                id
            };
            let (effective_mid, _) = seg_state.reattach_guard.resolve_replay_item_id(&mid);
            let deferred_preload = seg_state.deferred_open_segments.take(&effective_mid);
            let entry = seg_state
                .msg_accum
                .entry(effective_mid.clone())
                .or_default();
            if let Some(preloaded_text) = deferred_preload
                && preloaded_text.len() > entry.len()
            {
                *entry = preloaded_text;
            }
            if !seg_state.reattach_guard.apply_chunk(
                &mid,
                entry,
                &chunk,
                seg_state.current_frame_seq,
            ) {
                return;
            }
            let _ = evt_tx
                .send(DriverEvent::AssistantText {
                    item_id: effective_mid,
                    text: entry.clone(),
                    streaming: true,
                })
                .await;
        }
        "agent_thought_chunk" => {
            let chunk = crate::driver::extract_acp_content_text(update);
            if chunk.is_empty() {
                return;
            }
            seg_state.finalize_active_message(evt_tx).await;
            let tid = if let Some(explicit) = update
                .get("messageId")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                let explicit_id = format!("{turn_tag}_th_{explicit}");
                if !is_generic_acp
                    && seg_state.active_thought_id.as_deref() != Some(explicit_id.as_str())
                {
                    seg_state.clear_active_thought();
                    seg_state.active_thought_id = Some(explicit_id.clone());
                }
                explicit_id
            } else if let Some(ref cur) = seg_state.active_thought_id {
                cur.clone()
            } else {
                seg_state.step_seq += 1;
                let id = format!("{provider_slug}_th_{turn_tag}_{}", seg_state.step_seq);
                seg_state.active_thought_id = Some(id.clone());
                id
            };
            let entry = seg_state.thought_accum.entry(tid.clone()).or_default();
            entry.push_str(&chunk);
            let _ = evt_tx
                .send(DriverEvent::ThinkingText {
                    item_id: tid,
                    text: entry.clone(),
                })
                .await;
        }
        "tool_call" | "tool_call_update" => {
            let Some(call_id) = update
                .get("toolCallId")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
            else {
                return;
            };
            let status = match update.get("status").and_then(Value::as_str) {
                Some("completed") => ToolCallStatus::Completed,
                Some("failed" | "error") => ToolCallStatus::Failed,
                Some("cancelled") if is_generic_acp => ToolCallStatus::Denied,
                Some("cancelled") => ToolCallStatus::Failed,
                Some("denied") => ToolCallStatus::Denied,
                _ => ToolCallStatus::Running,
            };
            seg_state.clear_active_thought();
            seg_state.finalize_active_message(evt_tx).await;
            let is_terminal = matches!(
                status,
                ToolCallStatus::Completed | ToolCallStatus::Failed | ToolCallStatus::Denied
            );
            let detail = if is_terminal {
                let prev = tool_cache.complete(&call_id);
                let _ = tool_raw_cache.complete(&call_id);
                map_acp_tool_detail(update, prev.as_ref())
            } else {
                let merged_raw = merge_acp_raw_tool_call(tool_raw_cache.get(&call_id), update);
                tool_raw_cache.insert(call_id.clone(), merged_raw);
                let mapped = map_acp_tool_detail(update, tool_cache.get(&call_id));
                tool_cache.insert(call_id.clone(), mapped.clone());
                mapped
            };
            let _ = evt_tx
                .send(DriverEvent::ToolCall {
                    call_id,
                    status,
                    detail,
                    background_task: None,
                })
                .await;
        }
        "plan" => {
            if let Some(entries) = update.get("entries").and_then(Value::as_array) {
                let lines: Vec<String> = entries
                    .iter()
                    .filter_map(|e| {
                        let content = e.get("content").and_then(Value::as_str)?.trim();
                        if content.is_empty() {
                            return None;
                        }
                        let st = e.get("status").and_then(Value::as_str).unwrap_or("pending");
                        let marker = match st {
                            "completed" => "[x]",
                            "in_progress" => "[~]",
                            _ => "[ ]",
                        };
                        Some(format!("{marker} {content}"))
                    })
                    .collect();
                if !lines.is_empty() {
                    let _ = evt_tx
                        .send(DriverEvent::Notice {
                            level: "info".into(),
                            message: format!("Plan:\n{}", lines.join("\n")),
                        })
                        .await;
                }
            }
        }
        "current_mode_update" => {
            if let Some(mode_id) = update
                .get("currentModeId")
                .or_else(|| update.get("modeId"))
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                && crate::should_apply_acp_mode_update(mode)
            {
                *mode = crate::parse_acp_wire_mode_id(mode_id);
            }
        }
        "config_option_update" => {
            let updated = parse_config_options(update);
            if !updated.is_empty() {
                *config_options = updated;
            }
        }
        "available_commands_update" => {
            let commands = parse_acp_available_commands(update);
            if !commands.is_empty() {
                let _ = evt_tx
                    .send(DriverEvent::SessionCommandsUpdated { commands })
                    .await;
            }
        }
        _ => {}
    }
}

pub(crate) fn parse_acp_available_commands(
    update: &Value,
) -> Vec<orbit_protocol::ProviderSlashCommand> {
    let Some(arr) = update
        .get("availableCommands")
        .or_else(|| update.get("available_commands"))
        .and_then(Value::as_array)
    else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for item in arr.iter().take(64) {
        let Some(raw_name) = item.get("name").and_then(Value::as_str) else {
            continue;
        };
        let clean = raw_name.trim().trim_start_matches('/').trim();
        if clean.is_empty() || clean.len() > 64 || clean.chars().any(char::is_control) {
            continue;
        }
        if !seen.insert(clean.to_ascii_lowercase()) {
            continue;
        }
        let description = item
            .get("description")
            .and_then(Value::as_str)
            .map(|d| truncate_preview(d.trim(), 240))
            .unwrap_or_default();
        let argument_hint = item
            .pointer("/input/hint")
            .or_else(|| item.get("argumentHint"))
            .or_else(|| item.get("argument_hint"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|h| truncate_preview(h, 120));
        out.push(orbit_protocol::ProviderSlashCommand {
            name: clean.to_string(),
            description,
            argument_hint,
        });
    }
    out
}

fn truncate_preview(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    let mut out: String = text.chars().take(max_chars).collect();
    out.push('…');
    out
}

fn extract_acp_tool_content_text(update: &Value) -> Option<String> {
    let arr = update.get("content").and_then(Value::as_array)?;
    let mut combined = String::new();
    for item in arr {
        let item_type = item.get("type").and_then(Value::as_str).unwrap_or("");
        if item_type == "diff" {
            continue;
        }
        let text = if item_type == "text" {
            item.get("text").and_then(Value::as_str)
        } else if item_type == "content" {
            item.pointer("/content/text").and_then(Value::as_str)
        } else {
            item.get("text")
                .or_else(|| item.pointer("/content/text"))
                .and_then(Value::as_str)
        };
        if let Some(t) = text
            && !t.is_empty()
        {
            if !combined.is_empty() {
                combined.push('\n');
            }
            combined.push_str(t);
        }
    }
    (!combined.trim().is_empty()).then(|| truncate_preview(&combined, 800))
}

fn merge_acp_raw_tool_call(prev: Option<&Value>, incoming: &Value) -> Value {
    let mut obj = prev.and_then(Value::as_object).cloned().unwrap_or_default();
    if let Some(inc) = incoming.as_object() {
        for key in ["toolCallId", "title", "kind", "rawInput", "locations"] {
            if let Some(v) = inc.get(key)
                && !v.is_null()
            {
                let empty_str = v.as_str().is_some_and(|s| s.trim().is_empty());
                if !empty_str {
                    obj.insert(key.to_string(), v.clone());
                }
            }
        }
    }
    Value::Object(obj)
}

fn infer_acp_kind_from_title(title: &str, raw_in: Option<&Value>) -> &'static str {
    let lower = title.trim().to_ascii_lowercase();
    match lower.as_str() {
        "bash" | "pwsh" | "shell" | "run_command" | "execute_command" | "terminal" => "execute",
        "str_replace_editor" => {
            if raw_in
                .and_then(|i| i.get("command").and_then(Value::as_str))
                .is_some_and(|c| c.eq_ignore_ascii_case("view"))
            {
                "read"
            } else {
                "edit"
            }
        }
        "edit"
        | "write"
        | "apply_patch"
        | "write_file"
        | "write_to_file"
        | "replace_file_content"
        | "multi_replace_file_content"
        | "delete_file"
        | "move_file" => "edit",
        "read" | "read_file" | "read_image" | "view_file" | "view_file_outline" => "read",
        "grep" | "glob" | "grep_search" | "find_by_name" | "web_search" | "web_fetch"
        | "search_web" | "read_url_content" => "search",
        _ => "",
    }
}

fn infer_acp_kind_from_prev(prev: Option<&ToolCallDetail>) -> &'static str {
    match prev {
        Some(ToolCallDetail::Shell { .. }) => "execute",
        Some(ToolCallDetail::FileEdit { .. }) => "edit",
        Some(ToolCallDetail::FileRead { .. }) => "read",
        Some(ToolCallDetail::Search { .. }) => "search",
        _ => "",
    }
}

/// Unified ACP tool-detail mapper combining all supported schema variants across Generic ACP and
/// built-in ACP providers (partial-patch preservation, diff extraction, content fallback, line
/// ranges, and managed-dispatch subagent launches).
pub(crate) fn map_acp_tool_detail(update: &Value, prev: Option<&ToolCallDetail>) -> ToolCallDetail {
    let raw_kind = update
        .get("kind")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let title = update
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or("tool");
    let raw_in = update.get("rawInput");
    let raw_out = update.get("rawOutput");
    let kind = if raw_kind.is_empty() || raw_kind.eq_ignore_ascii_case("other") {
        let from_title = infer_acp_kind_from_title(title, raw_in);
        if !from_title.is_empty() {
            from_title
        } else {
            infer_acp_kind_from_prev(prev)
        }
    } else {
        raw_kind
    };

    if crate::managed_dispatch::is_launch_call_with_prev(title, raw_in, prev)
        || matches!(prev, Some(ToolCallDetail::Subagent { .. }))
    {
        return crate::managed_dispatch::acp_detail(update, prev);
    }

    if let Some(orbit_generic) =
        crate::managed_dispatch::generic_orbit_mcp_detail(title, raw_in, prev, None)
    {
        return orbit_generic;
    }

    let out_preview = raw_out
        .and_then(|o| {
            if let Some(s) = o.as_str() {
                (!s.trim().is_empty()).then(|| truncate_preview(s, 800))
            } else {
                o.get("output")
                    .or_else(|| o.get("stdout"))
                    .or_else(|| o.get("content"))
                    .or_else(|| o.get("result"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .map(|s| truncate_preview(s, 800))
            }
        })
        .or_else(|| extract_acp_tool_content_text(update));

    if kind == "execute"
        || (!matches!(
            kind,
            "edit" | "write" | "delete" | "move" | "read" | "search" | "fetch"
        ) && raw_in
            .and_then(|i| {
                i.get("command")
                    .or_else(|| i.get("CommandLine"))
                    .or_else(|| i.get("cmd"))
            })
            .is_some())
    {
        let (prev_cmd, prev_cwd, prev_exit, prev_out) = match prev {
            Some(ToolCallDetail::Shell {
                command,
                cwd,
                exit_code,
                output_preview,
            }) => (
                Some(command.clone()),
                cwd.clone(),
                *exit_code,
                output_preview.clone(),
            ),
            _ => (None, None, None, None),
        };
        let command = raw_in
            .and_then(|i| {
                i.get("command")
                    .or_else(|| i.get("CommandLine"))
                    .or_else(|| i.get("cmd"))
            })
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or(prev_cmd)
            .unwrap_or_else(|| title.to_string());
        let cwd = crate::extract_acp_shell_cwd(raw_in).or(prev_cwd);
        let exit_code = raw_out
            .and_then(|o| o.get("exitCode").or_else(|| o.get("exit_code")))
            .and_then(Value::as_i64)
            .and_then(|c| i32::try_from(c).ok())
            .or(prev_exit);
        return ToolCallDetail::Shell {
            command,
            cwd,
            exit_code,
            output_preview: out_preview.or(prev_out),
        };
    }

    if matches!(kind, "edit" | "write" | "delete" | "move") {
        let (prev_path, prev_diff) = match prev {
            Some(ToolCallDetail::FileEdit { path, unified_diff }) => {
                (Some(path.clone()), unified_diff.clone())
            }
            _ => (None, None),
        };
        let raw_patch_input = raw_in
            .and_then(|i| i.get("input").or_else(|| i.get("patch")))
            .and_then(Value::as_str)
            .filter(|s| {
                s.contains("*** Begin Patch")
                    || s.contains("*** Update File:")
                    || s.contains("*** Add File:")
                    || s.contains("*** Delete File:")
                    || s.contains("\n@@ ")
            });
        let patch_path = raw_patch_input.and_then(|patch| {
            patch.lines().find_map(|line| {
                line.strip_prefix("*** Update File:")
                    .or_else(|| line.strip_prefix("*** Add File:"))
                    .or_else(|| line.strip_prefix("*** Delete File:"))
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
        });
        let path = raw_in
            .and_then(|i| {
                i.get("path")
                    .or_else(|| i.get("Path"))
                    .or_else(|| i.get("file_path"))
                    .or_else(|| i.get("filePath"))
                    .or_else(|| i.get("TargetFile"))
            })
            .and_then(Value::as_str)
            .or(patch_path)
            .or_else(|| update.pointer("/locations/0/path").and_then(Value::as_str))
            .map(ToOwned::to_owned)
            .or(prev_path)
            .unwrap_or_else(|| title.to_string());

        let diff = update
            .get("content")
            .and_then(Value::as_array)
            .and_then(|arr| {
                arr.iter().find_map(|item| {
                    if item.get("type").and_then(Value::as_str) == Some("diff") {
                        let old_t = item.get("oldText").and_then(Value::as_str).unwrap_or("");
                        let new_t = item.get("newText").and_then(Value::as_str).unwrap_or("");
                        crate::build_compact_unified_diff(&path, old_t, new_t)
                    } else {
                        None
                    }
                })
            })
            .or_else(|| {
                let raw_in = raw_in?;
                let old_t = raw_in
                    .get("old_string")
                    .or_else(|| raw_in.get("oldString"))
                    .or_else(|| raw_in.get("old_text"))
                    .or_else(|| raw_in.get("oldText"))
                    .or_else(|| raw_in.get("old_str"))
                    .and_then(Value::as_str);
                let new_t = raw_in
                    .get("new_string")
                    .or_else(|| raw_in.get("newString"))
                    .or_else(|| raw_in.get("new_text"))
                    .or_else(|| raw_in.get("newText"))
                    .or_else(|| raw_in.get("new_str"))
                    .and_then(Value::as_str);
                if let (Some(o), Some(n)) = (old_t, new_t) {
                    return crate::build_compact_unified_diff(&path, o, n);
                }
                raw_patch_input
                    .map(|patch| crate::compact_unified_diff(patch, crate::MAX_UNIFIED_DIFF_BYTES))
            })
            .or(prev_diff);

        return ToolCallDetail::FileEdit {
            path,
            unified_diff: diff,
        };
    }

    if kind == "read" {
        let (prev_path, prev_start, prev_end) = match prev {
            Some(ToolCallDetail::FileRead {
                path,
                start_line,
                end_line,
            }) => (Some(path.clone()), *start_line, *end_line),
            _ => (None, None, None),
        };
        let path = raw_in
            .and_then(|i| {
                i.get("path")
                    .or_else(|| i.get("Path"))
                    .or_else(|| i.get("file_path"))
                    .or_else(|| i.get("filePath"))
                    .or_else(|| i.get("AbsolutePath"))
            })
            .and_then(Value::as_str)
            .or_else(|| update.pointer("/locations/0/path").and_then(Value::as_str))
            .map(ToOwned::to_owned)
            .or(prev_path)
            .unwrap_or_else(|| title.to_string());
        let start_line = raw_in
            .and_then(|i| {
                i.get("startLine")
                    .or_else(|| i.get("start_line"))
                    .or_else(|| i.get("offset"))
            })
            .and_then(Value::as_u64)
            .and_then(|n| u32::try_from(n).ok())
            .or(prev_start);
        let end_line = raw_in
            .and_then(|i| i.get("endLine").or_else(|| i.get("end_line")))
            .and_then(Value::as_u64)
            .and_then(|n| u32::try_from(n).ok())
            .or_else(|| {
                let lim = raw_in
                    .and_then(|i| i.get("limit"))
                    .and_then(Value::as_u64)
                    .and_then(|n| u32::try_from(n).ok())?;
                start_line.map(|s| s.saturating_add(lim.saturating_sub(1)))
            })
            .or(prev_end);
        return ToolCallDetail::FileRead {
            path,
            start_line,
            end_line,
        };
    }

    if matches!(kind, "search" | "fetch") {
        let (prev_query, prev_scope) = match prev {
            Some(ToolCallDetail::Search { query, scope }) => (Some(query.clone()), scope.clone()),
            _ => (None, None),
        };
        let query = raw_in
            .and_then(|i| {
                i.get("query")
                    .or_else(|| i.get("pattern"))
                    .or_else(|| i.get("url"))
            })
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or(prev_query)
            .unwrap_or_else(|| title.to_string());
        let scope = raw_in
            .and_then(|i| i.get("path").or_else(|| i.get("scope")))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or(prev_scope);
        return ToolCallDetail::Search { query, scope };
    }

    if let Some(existing) = prev {
        return existing.clone();
    }

    ToolCallDetail::Generic {
        tool_name: title.to_string(),
        arguments_json: raw_in.map(Value::to_string).unwrap_or_default(),
    }
}

pub(crate) fn parse_acp_question_items(q_arr: &[Value]) -> Vec<QuestionItem> {
    q_arr
        .iter()
        .enumerate()
        .map(|(idx, q)| {
            let question = q
                .get("question")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let options = q
                .get("options")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(|item| {
                            item.as_str()
                                .or_else(|| item.get("label").and_then(Value::as_str))
                                .or_else(|| item.get("value").and_then(Value::as_str))
                                .map(ToOwned::to_owned)
                        })
                        .collect()
                })
                .unwrap_or_default();
            let is_multi_select = q
                .get("is_multi_select")
                .or_else(|| q.get("multiSelect"))
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let header = q
                .get("header")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|h| !h.is_empty() && *h != question.trim())
                .map(ToOwned::to_owned);
            QuestionItem {
                id: format!("q{idx}"),
                header,
                question,
                options,
                is_multi_select,
            }
        })
        .collect()
}

pub(crate) async fn emit_post_permission_status(
    pending_perms: &HashMap<String, PendingAcpPerm>,
    pending_perm_order: &mut VecDeque<String>,
    active_turn_id: &Option<String>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    while let Some(front) = pending_perm_order.front() {
        if pending_perms.contains_key(front) {
            break;
        }
        pending_perm_order.pop_front();
    }
    if let Some(next_req_id) = pending_perm_order.front().cloned() {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(
                AgentStatus::AwaitingPermission {
                    turn_id: active_turn_id.clone().unwrap_or_default(),
                    request_id: next_req_id,
                },
            ))
            .await;
    } else if let Some(tid) = active_turn_id {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                turn_id: tid.clone(),
            }))
            .await;
    }
}

/// Unified ACP `session/request_permission` handler supporting BOTH interactive questions
/// (`parse_acp_question_items`) and FIFO concurrent permission queueing (`pending_perm_order`)
/// across Generic ACP and all 9 built-in ACP providers.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn handle_acp_permission_request(
    perm_id_prefix: &str,
    val: &Value,
    mode: &SessionMode,
    workspace_cwd: &Path,
    attachments_dir: Option<&Path>,
    active_turn_id: &Option<String>,
    frame_seq: Option<u64>,
    shim: &ShimClient,
    tool_raw_cache: &ToolCallCache<Value>,
    pending_perms: &mut HashMap<String, PendingAcpPerm>,
    pending_perm_order: &mut VecDeque<String>,
    resolved_perms: &ResolvedPermissionTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let rpc_id = val["id"].clone();
    let provider_rpc_id_json =
        serde_json::to_string(&rpc_id).unwrap_or_else(|_| "null".to_string());
    // R21-03: If this exact `(rpc_id, frame_seq)` permission request was ALREADY durably resolved
    // in the same shim generation (replayed due to lagged shim cursor), skip silently.
    if resolved_perms
        .lookup_resolved(&provider_rpc_id_json, frame_seq)
        .is_some()
    {
        return;
    }
    let params = &val["params"];
    let raw_tool_call = &params["toolCall"];
    let cached_tool_call = raw_tool_call
        .get("toolCallId")
        .and_then(Value::as_str)
        .and_then(|id| tool_raw_cache.get(id));
    let enriched_tool_call = match cached_tool_call {
        Some(prev) => merge_acp_raw_tool_call(Some(prev), raw_tool_call),
        None => raw_tool_call.clone(),
    };
    let tool_call = &enriched_tool_call;
    let options = params["options"].as_array().cloned().unwrap_or_default();

    let perm_options = crate::AcpPermissionOptions::parse(&options);

    // Interactive question support for BOTH Generic ACP and built-in ACP providers!
    if let Some(q_arr) = tool_call
        .pointer("/rawInput/questions")
        .and_then(Value::as_array)
        && !q_arr.is_empty()
    {
        let parsed_questions = parse_acp_question_items(q_arr);
        let req_id = format!("acp_q_{}", uuid::Uuid::new_v4().simple());
        pending_perms.insert(
            req_id.clone(),
            PendingAcpPerm {
                rpc_id,
                perm_options,
                is_question: true,
                raw_questions: parsed_questions.clone(),
                source_shim_seq: frame_seq.unwrap_or(0),
            },
        );
        if !pending_perm_order.contains(&req_id) {
            pending_perm_order.push_back(req_id.clone());
        }
        // Emit QuestionRequest BEFORE AwaitingPermission so listeners see the prompt payload first.
        let _ = evt_tx
            .send(DriverEvent::QuestionRequest {
                request_id: req_id.clone(),
                questions: parsed_questions,
            })
            .await;
        if pending_perm_order.len() == 1 {
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id: active_turn_id.clone().unwrap_or_default(),
                        request_id: req_id,
                    },
                ))
                .await;
        }
        return;
    }

    let raw_kind_str = tool_call.get("kind").and_then(Value::as_str).unwrap_or("");
    let kind_str = if raw_kind_str.is_empty() || raw_kind_str.eq_ignore_ascii_case("other") {
        let title_hint = tool_call.get("title").and_then(Value::as_str).unwrap_or("");
        infer_acp_kind_from_title(title_hint, tool_call.get("rawInput"))
    } else {
        raw_kind_str
    };
    let is_attachment_read = kind_str == "read"
        && attachments_dir.is_some_and(|dir| {
            tool_call
                .get("rawInput")
                .and_then(|i| {
                    i.get("path")
                        .or_else(|| i.get("Path"))
                        .or_else(|| i.get("file_path"))
                        .or_else(|| i.get("filePath"))
                        .or_else(|| i.get("AbsolutePath"))
                })
                .and_then(Value::as_str)
                .or_else(|| {
                    tool_call
                        .pointer("/locations/0/path")
                        .and_then(Value::as_str)
                })
                .is_some_and(|p| is_path_within_dir(Path::new(p), dir))
        });

    let plan_approval = crate::plan_approval::extract_plan_approval_from_acp_tool_call(
        tool_call,
        mode,
        workspace_cwd,
        "acp_plan",
    );

    let auto_approve = plan_approval.is_none()
        && (is_attachment_read
            || matches!(mode, SessionMode::FullAccess)
            || (matches!(mode, SessionMode::AcceptEdits)
                && matches!(
                    kind_str,
                    "edit" | "write" | "delete" | "move" | "read" | "search"
                )));

    let auto_allow_opt = if matches!(mode, SessionMode::FullAccess) {
        perm_options
            .allow_once
            .as_ref()
            .or(perm_options.allow_always.as_ref())
    } else {
        perm_options.allow_once.as_ref()
    };
    if auto_approve && let Some(allow_opt) = auto_allow_opt {
        let resp = json!({
            "jsonrpc": "2.0",
            "id": rpc_id,
            "result": {
                "outcome": {
                    "outcome": "selected",
                    "optionId": allow_opt
                }
            }
        })
        .to_string();
        let _ = shim.write_stdin_line(resp).await;
        return;
    }

    let existing_req_id = pending_perms
        .iter()
        .find(|(_, p)| !p.is_question && p.rpc_id == rpc_id)
        .map(|(id, _)| id.clone());
    let req_id = existing_req_id
        .unwrap_or_else(|| format!("{perm_id_prefix}{}", uuid::Uuid::new_v4().simple()));
    let title = plan_approval
        .as_ref()
        .and_then(|p| p.plan_title.clone())
        .unwrap_or_else(|| {
            tool_call
                .get("title")
                .and_then(Value::as_str)
                .unwrap_or("Approve tool execution")
                .to_string()
        });
    let authoritative = crate::acp_tool_call_has_authoritative_identity(tool_call);
    let detail = if plan_approval.is_none() && !authoritative {
        crate::acp_title_only_detail(&title, tool_call)
    } else {
        map_acp_tool_detail(tool_call, None)
    };
    let allowed_decisions = perm_options.allowed_decisions(plan_approval.is_some(), authoritative);
    let provider_routing_json =
        serde_json::to_string(&perm_options).unwrap_or_else(|_| "{}".to_string());

    pending_perms.insert(
        req_id.clone(),
        PendingAcpPerm {
            rpc_id,
            perm_options,
            is_question: false,
            raw_questions: Vec::new(),
            source_shim_seq: frame_seq.unwrap_or(0),
        },
    );
    if !pending_perm_order.contains(&req_id) {
        pending_perm_order.push_back(req_id.clone());
    }

    let _ = evt_tx
        .send(DriverEvent::PermissionRouteRegistered {
            request_id: req_id.clone(),
            provider_rpc_id_json,
            provider_routing_json,
        })
        .await;
    let _ = evt_tx
        .send(DriverEvent::PermissionRequest {
            request_id: req_id.clone(),
            title,
            detail,
            allowed_decisions,
            plan_approval,
        })
        .await;
    if pending_perm_order.len() == 1 {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(
                AgentStatus::AwaitingPermission {
                    turn_id: active_turn_id.clone().unwrap_or_default(),
                    request_id: req_id,
                },
            ))
            .await;
    }
}

#[derive(Debug, Default, Clone, PartialEq)]
pub(crate) struct ParsedAcpUsageBreakdown {
    pub(crate) input_tokens: u64,
    pub(crate) output_tokens: u64,
    pub(crate) cache_read_tokens: u64,
    pub(crate) cache_write_tokens: u64,
    pub(crate) last_call_prompt_tokens: Option<u64>,
    pub(crate) reported_cost_usd: Option<f64>,
}

pub(crate) fn parse_acp_usage_value(usage: &Value) -> Option<ParsedAcpUsageBreakdown> {
    let raw_input = usage
        .get("inputTokens")
        .or_else(|| usage.get("input_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let output_tokens = usage
        .get("outputTokens")
        .or_else(|| usage.get("output_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cache_read_tokens = usage
        .get("cachedReadTokens")
        .or_else(|| usage.get("cacheReadInputTokens"))
        .or_else(|| usage.get("cache_read_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cache_write_tokens = usage
        .get("cachedWriteTokens")
        .or_else(|| usage.get("cacheCreationInputTokens"))
        .or_else(|| usage.get("cache_write_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let thought_tokens = usage
        .get("thoughtTokens")
        .or_else(|| usage.get("reasoningTokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let total_tokens = usage
        .get("totalTokens")
        .or_else(|| usage.get("total_tokens"))
        .and_then(Value::as_u64);

    // Some ACP agents report `inputTokens` inclusive of cached read/write tokens (OpenAI style),
    // while others report uncached input only (Anthropic style). Use `totalTokens` to disambiguate,
    // handling both separated and reasoning-inclusive `outputTokens` shapes.
    let inclusive_sum = raw_input
        .saturating_add(output_tokens)
        .saturating_add(thought_tokens);
    let input_plus_output = raw_input.saturating_add(output_tokens);
    let cached_total = cache_read_tokens.saturating_add(cache_write_tokens);
    let input_tokens = if cached_total > 0
        && raw_input >= cached_total
        && (total_tokens == Some(inclusive_sum) || total_tokens == Some(input_plus_output))
    {
        raw_input.saturating_sub(cached_total)
    } else {
        raw_input
    };
    if input_tokens == 0 && output_tokens == 0 && cache_read_tokens == 0 && cache_write_tokens == 0
    {
        return None;
    }
    let prompt_total = input_tokens
        .saturating_add(cache_read_tokens)
        .saturating_add(cache_write_tokens);
    let reported_cost_usd = usage
        .get("costUsd")
        .or_else(|| usage.get("cost_usd"))
        .or_else(|| usage.get("total_cost_usd"))
        .or_else(|| usage.get("cost").and_then(|c| c.get("amount")))
        .and_then(Value::as_f64)
        .filter(|c| c.is_finite() && *c > 0.0);
    Some(ParsedAcpUsageBreakdown {
        input_tokens,
        output_tokens,
        cache_read_tokens,
        cache_write_tokens,
        last_call_prompt_tokens: (prompt_total > 0).then_some(prompt_total),
        reported_cost_usd,
    })
}

pub(crate) async fn handle_acp_usage_session_update(
    update: &Value,
    turn_usage: &mut AcpTurnUsageAccumulator,
    current_model: Option<&str>,
    is_historical_recovery: bool,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    if update.get("sessionUpdate").and_then(Value::as_str) != Some("usage_update") {
        return;
    }
    let used = update.get("used").and_then(Value::as_u64);
    let size = update
        .get("size")
        .and_then(Value::as_u64)
        .filter(|&w| w > 0);
    if let Some(w) = size {
        turn_usage.context_window_tokens = Some(w);
    }
    if let Some(u) = used {
        turn_usage.last_call_prompt_tokens = Some(u);
    }
    if let Some(prompt_tokens) = used.or(turn_usage.last_call_prompt_tokens)
        && !is_historical_recovery
    {
        let _ = evt_tx
            .send(DriverEvent::ContextTelemetry {
                prompt_tokens,
                context_window_tokens: size.or(turn_usage.context_window_tokens),
            })
            .await;
    }
    if let Some(usage_val) = update.get("usage").or_else(|| {
        (update.get("inputTokens").is_some()
            || update.get("input_tokens").is_some()
            || update.get("outputTokens").is_some()
            || update.get("output_tokens").is_some())
        .then_some(update)
    }) && let Some(parsed) = parse_acp_usage_value(usage_val)
    {
        turn_usage.input_tokens = parsed.input_tokens;
        turn_usage.output_tokens = parsed.output_tokens;
        turn_usage.cache_read_tokens = parsed.cache_read_tokens;
        turn_usage.cache_write_tokens = parsed.cache_write_tokens;
        if parsed.reported_cost_usd.is_some() {
            turn_usage.reported_cost_usd = parsed.reported_cost_usd;
        }
        if turn_usage.model.is_none() {
            turn_usage.model = current_model.map(ToOwned::to_owned);
        }
        if !is_historical_recovery {
            let _ = evt_tx
                .send(DriverEvent::TurnUsageProgress {
                    input_tokens: turn_usage.input_tokens,
                    output_tokens: turn_usage.output_tokens,
                    cache_read_tokens: turn_usage.cache_read_tokens,
                    cache_write_tokens: turn_usage.cache_write_tokens,
                    last_call_prompt_tokens: turn_usage.last_call_prompt_tokens,
                    inference_steps: None,
                    last_call_cache_hit_pct: orbit_protocol::compute_cache_hit_pct(
                        turn_usage.input_tokens,
                        turn_usage.cache_read_tokens,
                        turn_usage.cache_write_tokens,
                    ),
                    cache_reset_count: 0,
                    reported_cost_usd: turn_usage.reported_cost_usd,
                    model: turn_usage.model.clone(),
                })
                .await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parse_acp_usage_disambiguates_inclusive_vs_exclusive_cached_inputs() {
        // Anthropic-style: inputTokens is uncached, totalTokens = input + cachedRead + output
        let anthropic = json!({
            "inputTokens": 400,
            "outputTokens": 150,
            "cachedReadTokens": 9_000,
            "cachedWriteTokens": 200,
            "totalTokens": 9_750
        });
        let p1 = parse_acp_usage_value(&anthropic).expect("anthropic usage");
        assert_eq!(p1.input_tokens, 400);
        assert_eq!(p1.cache_read_tokens, 9_000);
        assert_eq!(p1.cache_write_tokens, 200);
        assert_eq!(p1.output_tokens, 150);

        // OpenAI-style: inputTokens already includes cachedReadTokens, totalTokens = input + output
        let openai = json!({
            "inputTokens": 9_400,
            "outputTokens": 150,
            "cachedReadTokens": 9_000,
            "totalTokens": 9_550
        });
        let p2 = parse_acp_usage_value(&openai).expect("openai usage");
        assert_eq!(p2.input_tokens, 400);
        assert_eq!(p2.cache_read_tokens, 9_000);
        assert_eq!(p2.output_tokens, 150);

        // OpenAI-compatible ACP where outputTokens already includes thoughtTokens + nested cost.amount
        let reasoning_included = json!({
            "inputTokens": 9_400,
            "outputTokens": 300,
            "thoughtTokens": 150,
            "cachedReadTokens": 9_000,
            "totalTokens": 9_700,
            "cost": { "amount": 0.042, "currency": "USD" }
        });
        let p3 = parse_acp_usage_value(&reasoning_included).expect("reasoning included");
        assert_eq!(p3.input_tokens, 400);
        assert_eq!(p3.cache_read_tokens, 9_000);
        assert_eq!(p3.output_tokens, 300);
        assert!((p3.reported_cost_usd.expect("cost") - 0.042).abs() < 1e-9);
    }

    #[tokio::test]
    async fn acp_usage_update_preserves_prior_used_when_only_size_arrives() {
        let (tx, mut rx) = mpsc::channel(8);
        let mut acc = AcpTurnUsageAccumulator {
            last_call_prompt_tokens: Some(42_000),
            ..Default::default()
        };
        let update = json!({
            "sessionUpdate": "usage_update",
            "size": 200_000
        });
        handle_acp_usage_session_update(&update, &mut acc, None, false, &tx).await;
        let evt = rx.recv().await.expect("context telemetry event");
        match evt {
            DriverEvent::ContextTelemetry {
                prompt_tokens,
                context_window_tokens,
            } => {
                assert_eq!(prompt_tokens, 42_000);
                assert_eq!(context_window_tokens, Some(200_000));
            }
            other => panic!("unexpected event: {other:?}"),
        }
    }

    #[test]
    fn map_acp_tool_detail_unwraps_split_lazy_mcp_updates_and_preserves_omitted_args() {
        let start = map_acp_tool_detail(
            &json!({
                "toolCallId": "acp_c1",
                "title": "Run call_mcp_tool",
                "kind": "execute",
                "status": "in_progress"
            }),
            None,
        );
        let done = map_acp_tool_detail(
            &json!({
                "toolCallId": "acp_c1",
                "status": "completed",
                "rawInput": {
                    "ServerName": "orbit",
                    "ToolName": "create_agent",
                    "Arguments": {
                        "provider": "codex",
                        "title": "ACP Split Codex",
                        "initial_prompt": "Check generic ACP split"
                    }
                },
                "rawOutput": { "agent_id": "ag_acp_split_1" }
            }),
            Some(&start),
        );
        assert!(matches!(
            done,
            ToolCallDetail::Subagent {
                child_agent_id: Some(ref cid),
                ref role,
                ref prompt_preview,
                provider: Some(orbit_protocol::ProviderKind::Codex),
                ..
            } if cid == "ag_acp_split_1"
                && role == "ACP Split Codex"
                && prompt_preview == "Check generic ACP split"
        ));

        let msg_start = map_acp_tool_detail(
            &json!({
                "toolCallId": "acp_c2",
                "title": "Run call_mcp_tool",
                "kind": "execute",
                "status": "in_progress"
            }),
            None,
        );
        let msg_mid = map_acp_tool_detail(
            &json!({
                "toolCallId": "acp_c2",
                "status": "in_progress",
                "rawInput": {
                    "ServerName": "orbit",
                    "ToolName": "send_agent_prompt",
                    "Arguments": { "agent_id": "ag_acp_split_1", "prompt": "Follow up ACP" }
                }
            }),
            Some(&msg_start),
        );
        let msg_done = map_acp_tool_detail(
            &json!({
                "toolCallId": "acp_c2",
                "status": "completed",
                "rawInput": {
                    "ServerName": "orbit",
                    "ToolName": "send_agent_prompt"
                }
            }),
            Some(&msg_mid),
        );
        assert!(matches!(
            msg_done,
            ToolCallDetail::Generic { ref tool_name, ref arguments_json }
                if tool_name == "mcp__orbit__send_agent_prompt"
                    && arguments_json.contains("ag_acp_split_1")
                    && arguments_json.contains("Follow up ACP")
        ));
    }

    #[test]
    fn dsh_grouped_config_options_parse_models_efforts_and_tuple_resolution() {
        let sess_val = json!({
            "sessionId": "dsh_sess_1",
            "configOptions": [
                {
                    "id": "model",
                    "name": "Model",
                    "category": "model",
                    "type": "select",
                    "currentValue": "[\"deepseek-spark\",\"DeepSeek-V4.1-Flash-1214\"]",
                    "options": [
                        {
                            "group": "deepseek-spark",
                            "name": "Local Spark",
                            "options": [
                                {
                                    "value": "[\"deepseek-spark\",\"DeepSeek-V4.1-Flash-1214\"]",
                                    "name": "DeepSeek-V4.1-Flash-1214 Local"
                                },
                                {
                                    "value": "[\"deepseek-official\",\"deepseek-v4-pro\"]",
                                    "name": "DeepSeek V4 Pro",
                                    "description": "Cloud flagship"
                                }
                            ]
                        }
                    ]
                },
                {
                    "id": "reasoning_effort",
                    "name": "Reasoning effort",
                    "category": "thought_level",
                    "type": "select",
                    "currentValue": "high",
                    "options": [
                        { "value": "off", "name": "Off" },
                        { "value": "low", "name": "Low" },
                        { "value": "medium", "name": "Medium" },
                        { "value": "high", "name": "High" },
                        { "value": "max", "name": "Max" }
                    ]
                }
            ]
        });

        let current = crate::acp::protocol::extract_current_model_from_session(&sess_val);
        assert_eq!(
            current.as_deref(),
            Some("[\"deepseek-spark\",\"DeepSeek-V4.1-Flash-1214\"]")
        );

        let models = crate::acp::protocol::parse_available_models(&sess_val, current.as_deref());
        assert_eq!(models.len(), 2);
        assert_eq!(
            models[0].id,
            "[\"deepseek-spark\",\"DeepSeek-V4.1-Flash-1214\"]"
        );
        assert_eq!(models[0].label, "DeepSeek-V4.1-Flash-1214 Local");
        assert!(models[0].is_default);
        assert_eq!(models[0].default_effort, Some(ReasoningEffort::High));
        assert_eq!(models[0].thinking_options.len(), 5);
        assert!(!models[1].is_default);
        assert_eq!(models[1].description, "Cloud flagship");

        let opts = crate::acp::protocol::parse_config_options(&sess_val);
        assert_eq!(
            crate::acp::protocol::find_model_config_option(&opts, "DeepSeek-V4.1-Flash-1214"),
            Some((
                "model".to_string(),
                "[\"deepseek-spark\",\"DeepSeek-V4.1-Flash-1214\"]".to_string()
            ))
        );
        assert_eq!(
            crate::acp::protocol::find_model_config_option(
                &opts,
                "deepseek-official/deepseek-v4-pro"
            ),
            Some((
                "model".to_string(),
                "[\"deepseek-official\",\"deepseek-v4-pro\"]".to_string()
            ))
        );
        assert!(crate::acp::protocol::model_config_matches_current(
            &opts,
            current.as_deref(),
            "DeepSeek-V4.1-Flash-1214"
        ));
        assert_eq!(
            crate::acp::protocol::find_effort_config_option(&opts, ReasoningEffort::Max),
            Some(("reasoning_effort".to_string(), "max".to_string()))
        );
    }

    #[test]
    fn dsh_kind_other_tools_map_to_rich_native_tool_details() {
        let bash = map_acp_tool_detail(
            &json!({
                "toolCallId": "c_bash",
                "title": "bash",
                "kind": "other",
                "rawInput": { "command": "cargo test" }
            }),
            None,
        );
        assert!(
            matches!(bash, ToolCallDetail::Shell { ref command, .. } if command == "cargo test")
        );

        let read = map_acp_tool_detail(
            &json!({
                "toolCallId": "c_read",
                "title": "read",
                "kind": "other",
                "rawInput": { "path": "/repo/src/main.rs", "offset": 10, "limit": 20 }
            }),
            None,
        );
        assert!(matches!(
            read,
            ToolCallDetail::FileRead {
                ref path,
                start_line: Some(10),
                end_line: Some(29),
            } if path == "/repo/src/main.rs"
        ));

        let edit = map_acp_tool_detail(
            &json!({
                "toolCallId": "c_edit",
                "title": "str_replace_editor",
                "kind": "other",
                "rawInput": { "command": "str_replace", "path": "/repo/Cargo.toml" }
            }),
            None,
        );
        assert!(
            matches!(edit, ToolCallDetail::FileEdit { ref path, .. } if path == "/repo/Cargo.toml")
        );

        let dsh_edit = map_acp_tool_detail(
            &json!({
                "toolCallId": "c_dsh_edit",
                "title": "edit",
                "kind": "other",
                "rawInput": {
                    "file_path": "/repo/src/lib.rs",
                    "old_string": "let x = 1;",
                    "new_string": "let x = 2;"
                }
            }),
            None,
        );
        match dsh_edit {
            ToolCallDetail::FileEdit { path, unified_diff } => {
                assert_eq!(path, "/repo/src/lib.rs");
                let diff = unified_diff.expect("DSH edit must synthesize unified_diff");
                assert!(diff.contains("-let x = 1;"), "diff={diff}");
                assert!(diff.contains("+let x = 2;"), "diff={diff}");
            }
            other => panic!("expected FileEdit, got {other:?}"),
        }

        let dsh_patch = map_acp_tool_detail(
            &json!({
                "toolCallId": "c_dsh_patch",
                "title": "apply_patch",
                "kind": "other",
                "rawInput": {
                    "input": "*** Begin Patch\n*** Update File: /repo/sample.txt\n@@\n-ALPHA=1\n+ALPHA=2\n*** End Patch\n"
                }
            }),
            None,
        );
        match dsh_patch {
            ToolCallDetail::FileEdit { path, unified_diff } => {
                assert_eq!(path, "/repo/sample.txt");
                let diff = unified_diff.expect("DSH apply_patch must populate unified_diff");
                assert!(diff.contains("-ALPHA=1"), "diff={diff}");
                assert!(diff.contains("+ALPHA=2"), "diff={diff}");
            }
            other => panic!("expected FileEdit, got {other:?}"),
        }

        let view = map_acp_tool_detail(
            &json!({
                "toolCallId": "c_view",
                "title": "str_replace_editor",
                "kind": "other",
                "rawInput": { "command": "view", "path": "/repo/README.md" }
            }),
            None,
        );
        assert!(
            matches!(view, ToolCallDetail::FileRead { ref path, .. } if path == "/repo/README.md")
        );

        let grep = map_acp_tool_detail(
            &json!({
                "toolCallId": "c_grep",
                "title": "grep",
                "kind": "other",
                "rawInput": { "pattern": "ProviderKind::Dsh", "path": "crates" }
            }),
            None,
        );
        assert!(matches!(
            grep,
            ToolCallDetail::Search {
                ref query,
                scope: Some(ref scope),
            } if query == "ProviderKind::Dsh" && scope == "crates"
        ));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn dsh_minimal_permission_request_enriches_from_cached_tool_call() {
        let mut mode = SessionMode::Default;
        let mut config_options = Vec::new();
        let mut seg_state = AcpStreamSegmentState::default();
        let mut tool_cache = ToolCallCache::default();
        let mut tool_raw_cache = ToolCallCache::default();
        let (evt_tx, mut evt_rx) = mpsc::channel(16);

        let start = json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_dsh_edit_1",
            "title": "edit",
            "kind": "other",
            "status": "in_progress",
            "rawInput": { "path": "/tmp/demo.rs", "old_text": "a", "new_text": "b" }
        });
        handle_acp_session_update(
            "dsh",
            false,
            &start,
            &mut mode,
            &mut config_options,
            &mut seg_state,
            &mut tool_cache,
            &mut tool_raw_cache,
            &evt_tx,
        )
        .await;
        let _ = evt_rx.recv().await;

        let (shim, _rx_frames) = orbit_shim::ShimClient::from_offline_replay_stream(
            0,
            0,
            Vec::new(),
            Vec::new(),
            Some("inst_dsh_perm".into()),
        );
        let mut pending_perms = HashMap::new();
        let mut pending_order = VecDeque::new();
        let resolved = ResolvedPermissionTracker::default();
        let perm_req = json!({
            "jsonrpc": "2.0",
            "id": 42,
            "method": "session/request_permission",
            "params": {
                "sessionId": "s1",
                "toolCall": { "toolCallId": "call_dsh_edit_1" },
                "options": [
                    { "optionId": "allow-once", "name": "Allow once", "kind": "allow_once" },
                    { "optionId": "reject-once", "name": "Reject", "kind": "reject_once" }
                ]
            }
        });

        // In Default mode, minimal toolCallId enriches into FileEdit detail with authoritative identity.
        handle_acp_permission_request(
            "acp_perm_",
            &perm_req,
            &SessionMode::Default,
            Path::new("/tmp"),
            None,
            &Some("turn_1".into()),
            Some(10),
            &shim,
            &tool_raw_cache,
            &mut pending_perms,
            &mut pending_order,
            &resolved,
            &evt_tx,
        )
        .await;
        let mut saw_file_edit_perm = false;
        while let Ok(evt) = evt_rx.try_recv() {
            if let DriverEvent::PermissionRequest { title, detail, .. } = evt {
                assert_eq!(title, "edit");
                assert!(
                    matches!(detail, ToolCallDetail::FileEdit { ref path, .. } if path == "/tmp/demo.rs")
                );
                saw_file_edit_perm = true;
            }
        }
        assert!(
            saw_file_edit_perm,
            "expected enriched FileEdit permission request"
        );

        // In AcceptEdits mode, cached DSH `edit` auto-approves without queueing a pending prompt.
        let perm_req_2 = json!({
            "jsonrpc": "2.0",
            "id": 43,
            "method": "session/request_permission",
            "params": {
                "sessionId": "s1",
                "toolCall": { "toolCallId": "call_dsh_edit_1" },
                "options": [
                    { "optionId": "allow-once", "name": "Allow once", "kind": "allow_once" },
                    { "optionId": "reject-once", "name": "Reject", "kind": "reject_once" }
                ]
            }
        });
        let before_pending = pending_perms.len();
        handle_acp_permission_request(
            "acp_perm_",
            &perm_req_2,
            &SessionMode::AcceptEdits,
            Path::new("/tmp"),
            None,
            &Some("turn_1".into()),
            Some(11),
            &shim,
            &tool_raw_cache,
            &mut pending_perms,
            &mut pending_order,
            &resolved,
            &evt_tx,
        )
        .await;
        assert_eq!(
            pending_perms.len(),
            before_pending,
            "AcceptEdits must auto-approve cached DSH edit instead of queueing a permission prompt"
        );
    }
}
