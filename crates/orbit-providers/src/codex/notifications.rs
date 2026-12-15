//! Maps Codex app-server notifications to Orbit events and turn transitions.

use std::collections::{HashMap, VecDeque};
use std::time::Duration;

use orbit_protocol::{
    AgentStatus, ProviderKind, ProviderSubagentStatus, SessionMode, TimelinePayload,
    ToolCallDetail, ToolCallStatus,
};
use serde_json::{Value, json};
use tokio::sync::mpsc;

use super::tools::{
    build_codex_file_change_detail, codex_shell_detail, map_codex_item_status, truncate_str,
};
use super::usage::CodexTurnUsageTracker;
use super::{CodexCollabSubagentTracker, map_codex_collab_agent_status};
use crate::driver::DriverEvent;

#[derive(Debug, Clone)]
pub(super) enum PendingCodexFallbackSettlement {
    Idle,
    Error(String),
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum CodexNotificationOutcome {
    ReadSubagent(String),
    Continue,
    TurnCompleted,
    ThreadClosed,
}

fn codex_fallback_settlement_grace() -> Duration {
    #[cfg(test)]
    {
        Duration::from_millis(80)
    }
    #[cfg(not(test))]
    {
        Duration::from_secs(2)
    }
}

fn codex_notification_thread(params: &Value) -> Option<&str> {
    params
        .get("threadId")
        .or_else(|| params.get("thread_id"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
}

pub(super) fn codex_notification_matches_thread(params: &Value, expected_thread_id: &str) -> bool {
    if expected_thread_id.is_empty() || expected_thread_id == "unknown" {
        return true;
    }
    codex_notification_thread(params).is_none_or(|id| id == expected_thread_id)
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn handle_codex_notification(
    parent_agent_id: &str,
    expected_thread_id: &str,
    method: &str,
    params: &Value,
    mode: &SessionMode,
    is_historical_recovery: bool,
    has_open_gates: bool,
    current_frame_seq: Option<u64>,
    native_turn_id: &mut Option<String>,
    client_turn_id: &mut Option<String>,
    thread_observed_active_for_turn: &mut bool,
    pending_fallback_settlement: &mut Option<(
        tokio::time::Instant,
        PendingCodexFallbackSettlement,
    )>,
    collab_subagents: &mut CodexCollabSubagentTracker,
    msg_accum: &mut HashMap<String, String>,
    thought_accum: &mut HashMap<String, String>,
    reattach_guard: &mut crate::driver::ReattachSegmentGuard,
    deferred_open_segments: &mut crate::driver::DeferredOpenSegments,
    tool_detail_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    pending_proposed_plan: &mut Option<String>,
    pending_synthetic_plan_gate: &mut Option<String>,
    pending_gate_order: &mut VecDeque<String>,
    usage_tracker: &mut CodexTurnUsageTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> CodexNotificationOutcome {
    if method == "thread/started" {
        collab_subagents
            .thread_started(
                parent_agent_id,
                expected_thread_id,
                &params["thread"],
                evt_tx,
            )
            .await;
        return CodexNotificationOutcome::Continue;
    }
    if !codex_notification_matches_thread(params, expected_thread_id) {
        if let Some(child) = codex_notification_thread(params) {
            collab_subagents
                .child_notification(child, method, params, evt_tx)
                .await;
        }
        return CodexNotificationOutcome::Continue;
    }
    match method {
        "turn/started" => {
            *pending_proposed_plan = None;
            *thread_observed_active_for_turn = true;
            *pending_fallback_settlement = None;
            if let Some(tid) = params.pointer("/turn/id").and_then(|v| v.as_str()) {
                *native_turn_id = Some(tid.to_string());
                if client_turn_id.is_none() {
                    *client_turn_id = Some(tid.to_string());
                }
            }
        }
        "thread/status/changed" => {
            let status_type = params
                .pointer("/status/type")
                .and_then(Value::as_str)
                .or_else(|| params.get("status").and_then(Value::as_str))
                .unwrap_or("");
            let turn_active = client_turn_id.is_some() || native_turn_id.is_some();
            match status_type {
                "active" if turn_active => {
                    *thread_observed_active_for_turn = true;
                    *pending_fallback_settlement = None;
                }
                "idle"
                    if !is_historical_recovery
                        && turn_active
                        && *thread_observed_active_for_turn
                        && !has_open_gates
                        && !matches!(
                            pending_fallback_settlement,
                            Some((_, PendingCodexFallbackSettlement::Error(_)))
                        ) =>
                {
                    *pending_fallback_settlement = Some((
                        tokio::time::Instant::now() + codex_fallback_settlement_grace(),
                        PendingCodexFallbackSettlement::Idle,
                    ));
                }
                "systemError" | "notLoaded" if !is_historical_recovery && turn_active => {
                    *pending_fallback_settlement = Some((
                        tokio::time::Instant::now() + codex_fallback_settlement_grace(),
                        PendingCodexFallbackSettlement::Error(format!(
                            "Codex thread entered `{status_type}` state before turn completed"
                        )),
                    ));
                }
                _ => {}
            }
        }
        "error" => {
            let will_retry = params
                .get("willRetry")
                .or_else(|| params.get("will_retry"))
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let err_msg = params
                .pointer("/error/message")
                .and_then(Value::as_str)
                .or_else(|| params.get("message").and_then(Value::as_str))
                .unwrap_or("Codex turn failed")
                .to_string();
            if !will_retry
                && !is_historical_recovery
                && (client_turn_id.is_some() || native_turn_id.is_some())
            {
                *pending_fallback_settlement = Some((
                    tokio::time::Instant::now() + codex_fallback_settlement_grace(),
                    PendingCodexFallbackSettlement::Error(err_msg),
                ));
            }
        }
        "thread/closed" => {
            if !is_historical_recovery && (client_turn_id.is_some() || native_turn_id.is_some()) {
                collab_subagents
                    .settle_all_running(ProviderSubagentStatus::Failed, evt_tx)
                    .await;
                return CodexNotificationOutcome::ThreadClosed;
            }
        }
        "item/agentMessage/delta" => {
            if client_turn_id.is_some() || native_turn_id.is_some() {
                *thread_observed_active_for_turn = true;
                *pending_fallback_settlement = None;
            }
            let turn_scope = native_turn_id
                .as_deref()
                .or(client_turn_id.as_deref())
                .unwrap_or("turn0");
            let item_id = params
                .get("itemId")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| format!("codex_msg_{turn_scope}"));
            let delta = params.get("delta").and_then(|v| v.as_str()).unwrap_or("");
            if !delta.is_empty() {
                let (effective_mid, _) = reattach_guard.resolve_replay_item_id(&item_id);
                let deferred_preload = deferred_open_segments.take(&effective_mid);
                let buf = msg_accum.entry(effective_mid.clone()).or_default();
                if let Some(preloaded_text) = deferred_preload
                    && preloaded_text.len() > buf.len()
                {
                    *buf = preloaded_text;
                }
                if !reattach_guard.apply_chunk(&item_id, buf, delta, current_frame_seq) {
                    return CodexNotificationOutcome::Continue;
                }
                let _ = evt_tx
                    .send(DriverEvent::AssistantText {
                        item_id: effective_mid,
                        text: buf.clone(),
                        streaming: true,
                    })
                    .await;
            }
        }
        "item/reasoning/summaryTextDelta" => {
            if client_turn_id.is_some() || native_turn_id.is_some() {
                *thread_observed_active_for_turn = true;
                *pending_fallback_settlement = None;
            }
            let turn_scope = native_turn_id
                .as_deref()
                .or(client_turn_id.as_deref())
                .unwrap_or("turn0");
            let item_id = params
                .get("itemId")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| format!("codex_rsn_{turn_scope}"));
            let delta = params.get("delta").and_then(|v| v.as_str()).unwrap_or("");
            if !delta.is_empty() {
                let buf = thought_accum.entry(item_id.clone()).or_default();
                buf.push_str(delta);
                let _ = evt_tx
                    .send(DriverEvent::ThinkingText {
                        item_id,
                        text: buf.clone(),
                    })
                    .await;
            }
        }
        "item/started" | "item/completed" => {
            if client_turn_id.is_some() || native_turn_id.is_some() {
                *thread_observed_active_for_turn = true;
                *pending_fallback_settlement = None;
            }
            let is_done = method == "item/completed";
            let Some(item) = params.get("item") else {
                return CodexNotificationOutcome::Continue;
            };
            let turn_scope = native_turn_id
                .as_deref()
                .or(client_turn_id.as_deref())
                .unwrap_or("turn0");
            let item_id = item
                .get("id")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| format!("codex_msg_{turn_scope}"));
            let item_type = item.get("type").and_then(|v| v.as_str()).unwrap_or("");

            match item_type {
                "agentMessage" | "AgentMessage" => {
                    if is_done {
                        let (effective_mid, is_reconcile) =
                            reattach_guard.resolve_replay_item_id(&item_id);
                        let deferred_preload = deferred_open_segments.take(&effective_mid);
                        let accum_text = msg_accum.remove(&effective_mid).or(deferred_preload);
                        let wire_text = item
                            .get("text")
                            .and_then(|v| v.as_str())
                            .map(ToOwned::to_owned);
                        let final_text = if is_reconcile {
                            accum_text.or(wire_text).unwrap_or_default()
                        } else {
                            wire_text.or(accum_text).unwrap_or_default()
                        };
                        if !final_text.is_empty() {
                            if !is_reconcile
                                && matches!(mode, SessionMode::Plan)
                                && let Some(proposed) =
                                    orbit_protocol::extract_codex_proposed_plan(&final_text)
                            {
                                *pending_proposed_plan = Some(proposed);
                            }
                            let _ = evt_tx
                                .send(DriverEvent::AssistantText {
                                    item_id: effective_mid,
                                    text: final_text,
                                    streaming: is_reconcile,
                                })
                                .await;
                        }
                    }
                }
                "plan" | "Plan" | "proposedPlan" | "ProposedPlan" => {
                    if is_done
                        && matches!(mode, SessionMode::Plan)
                        && let Some(plan_text) = item
                            .get("text")
                            .or_else(|| item.get("plan"))
                            .or_else(|| item.get("markdown"))
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    {
                        *pending_proposed_plan = Some(plan_text.to_string());
                    }
                }
                "commandExecution" | "CommandExecution" => {
                    let status =
                        map_codex_item_status(item.get("status").and_then(|v| v.as_str()), is_done);
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: item_id,
                            status,
                            detail: codex_shell_detail(item),
                            background_task: None,
                        })
                        .await;
                }
                "fileChange" | "FileChange" => {
                    let changes = item
                        .get("changes")
                        .and_then(|v| v.as_array())
                        .cloned()
                        .unwrap_or_default();
                    let detail = build_codex_file_change_detail(&changes);
                    if is_done {
                        tool_detail_cache.complete(&item_id);
                    } else {
                        tool_detail_cache.insert(item_id.clone(), detail.clone());
                    }
                    let status =
                        map_codex_item_status(item.get("status").and_then(|v| v.as_str()), is_done);
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: item_id,
                            status,
                            detail,
                            background_task: None,
                        })
                        .await;
                }
                "webSearch" | "WebSearch" => {
                    let query = item
                        .get("query")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let status =
                        map_codex_item_status(item.get("status").and_then(|v| v.as_str()), is_done);
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: item_id,
                            status,
                            detail: ToolCallDetail::Search { query, scope: None },
                            background_task: None,
                        })
                        .await;
                }
                "mcpToolCall" | "McpToolCall" => {
                    let server = item.get("server").and_then(|v| v.as_str()).unwrap_or("mcp");
                    let tool = item.get("tool").and_then(|v| v.as_str()).unwrap_or("tool");
                    let previous = tool_detail_cache.complete(&item_id);
                    let detail = if matches!(previous, Some(ToolCallDetail::Subagent { .. }))
                        || ((server.eq_ignore_ascii_case("orbit")
                            || tool.starts_with("mcp_orbit_")
                            || tool.starts_with("mcp__orbit__"))
                            && crate::managed_dispatch::is_launch(tool))
                    {
                        let dispatch = crate::managed_dispatch::detail(
                            &item["arguments"],
                            &item["result"],
                            previous.as_ref(),
                        );
                        if !is_done {
                            tool_detail_cache.insert(item_id.clone(), dispatch.clone());
                        }
                        dispatch
                    } else {
                        ToolCallDetail::Generic {
                            tool_name: format!("{server}/{tool}"),
                            arguments_json: truncate_str(&item["arguments"].to_string(), 800),
                        }
                    };
                    let status =
                        map_codex_item_status(item.get("status").and_then(|v| v.as_str()), is_done);
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: item_id,
                            status,
                            detail,
                            background_task: None,
                        })
                        .await;
                }
                "subAgentActivity" | "SubAgentActivity" => {
                    return collab_subagents
                        .activity(parent_agent_id, expected_thread_id, item, is_done, evt_tx)
                        .await;
                }
                "collabAgentToolCall" | "CollabAgentToolCall" => {
                    let mut receiver_ids: Vec<String> = item
                        .get("receiverThreadIds")
                        .and_then(Value::as_array)
                        .map(|arr| {
                            arr.iter()
                                .filter_map(Value::as_str)
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(ToOwned::to_owned)
                                .collect()
                        })
                        .unwrap_or_default();
                    if receiver_ids.is_empty()
                        && let Some(single) = item
                            .get("receiverThreadId")
                            .or_else(|| item.get("threadId"))
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    {
                        receiver_ids.push(single.to_string());
                    }
                    let title = item
                        .get("prompt")
                        .or_else(|| item.get("tool"))
                        .and_then(|v| v.as_str())
                        .map(|s| truncate_str(s, 72))
                        .unwrap_or_else(|| "Codex Subagent".to_string());
                    let raw_item_status = item.get("status").and_then(|v| v.as_str());
                    let st = map_codex_item_status(raw_item_status, is_done);
                    let default_pstatus = if raw_item_status == Some("interrupted") {
                        ProviderSubagentStatus::Canceled
                    } else {
                        match st {
                            ToolCallStatus::Running => ProviderSubagentStatus::Running,
                            ToolCallStatus::Completed => ProviderSubagentStatus::Completed,
                            ToolCallStatus::Failed | ToolCallStatus::Denied => {
                                ProviderSubagentStatus::Failed
                            }
                        }
                    };
                    let model_opt = item
                        .get("model")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(ToOwned::to_owned);
                    // Receiver IDs can arrive before their states. A successful spawn
                    // completes the tool, not the new thread.
                    let states = item.get("agentsStates").and_then(Value::as_object);
                    let mut resolved_ids = receiver_ids;
                    if let Some(states) = states {
                        for id in states.keys() {
                            if !id.trim().is_empty() && !resolved_ids.contains(id) {
                                resolved_ids.push(id.clone());
                            }
                        }
                    }
                    resolved_ids.retain(|id| id != expected_thread_id);
                    if resolved_ids.is_empty() {
                        resolved_ids.push(item_id.clone());
                    }
                    for tid in &resolved_ids {
                        let state = states.and_then(|map| map.get(tid));
                        let mut desc = collab_subagents.descriptor(parent_agent_id, tid);
                        if desc.title == "Codex Subagent" || item["tool"] == "spawnAgent" {
                            desc.title = title.clone();
                        }
                        if model_opt.is_some() {
                            desc.model.clone_from(&model_opt);
                        }
                        desc.status = state
                            .and_then(|s| s["status"].as_str())
                            .map(map_codex_collab_agent_status)
                            .unwrap_or(
                                if item["tool"] == "spawnAgent"
                                    && tid != &item_id
                                    && st == ToolCallStatus::Completed
                                {
                                    desc.status
                                } else {
                                    default_pstatus
                                },
                            );
                        collab_subagents.publish(desc, evt_tx).await;
                        let message = match state {
                            Some(state) => state["message"]
                                .as_str()
                                .map(|msg| (format!("codex_sub_{item_id}_{tid}"), msg)),
                            None if is_done && states.is_none_or(|m| m.is_empty()) => {
                                item["result"]
                                    .as_str()
                                    .map(|msg| (format!("codex_sub_{item_id}"), msg))
                            }
                            _ => None,
                        };
                        if let Some((id, msg)) = message.filter(|(_, msg)| !msg.trim().is_empty()) {
                            let _ = evt_tx
                                .send(DriverEvent::ProviderSubagentTimeline {
                                    subagent_id: tid.clone(),
                                    payload: TimelinePayload::AssistantMessage {
                                        item_id: id,
                                        text: msg.to_owned(),
                                        streaming: false,
                                    },
                                    dedupe_key: None,
                                })
                                .await;
                        }
                    }

                    if is_done {
                        let orphan_terminal = if default_pstatus == ProviderSubagentStatus::Running
                        {
                            ProviderSubagentStatus::Completed
                        } else {
                            default_pstatus
                        };
                        collab_subagents
                            .settle_orphaned_placeholders(
                                &item_id,
                                &resolved_ids,
                                orphan_terminal,
                                evt_tx,
                            )
                            .await;
                    }

                    let primary_child_id =
                        resolved_ids.first().filter(|id| *id != &item_id).cloned();
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: item_id,
                            status: st,
                            detail: ToolCallDetail::Subagent {
                                child_agent_id: primary_child_id,
                                role: "Codex Subagent".into(),
                                prompt_preview: title,
                                provider: Some(ProviderKind::Codex),
                                model: model_opt.as_deref().map(ToOwned::to_owned),
                                error_preview: None,
                            },
                            background_task: None,
                        })
                        .await;
                }
                "contextCompaction" | "ContextCompaction" => {
                    let (level, message) = if is_done {
                        ("compaction", "Context compacted")
                    } else {
                        ("compaction_live", "Compacting context…")
                    };
                    let _ = evt_tx
                        .send(DriverEvent::Notice {
                            level: level.into(),
                            message: message.into(),
                        })
                        .await;
                }
                _ => {}
            }
        }
        "thread/compacted" => {
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "compaction".into(),
                    message: "Context compacted".into(),
                })
                .await;
            let _ = evt_tx.send(usage_tracker.reset_context()).await;
        }
        "thread/tokenUsage/updated" => {
            usage_tracker.on_token_usage_updated(params);
            if let Some(telemetry) = usage_tracker.context_telemetry() {
                let _ = evt_tx.send(telemetry).await;
            }
            if !is_historical_recovery
                && let Some(progress_evt) = usage_tracker.current_turn_progress()
            {
                let _ = evt_tx.send(progress_evt).await;
            }
        }
        "turn/completed" => {
            let completed_turn_id = client_turn_id
                .clone()
                .or_else(|| native_turn_id.clone())
                .unwrap_or_default();
            *native_turn_id = None;
            *client_turn_id = None;
            *thread_observed_active_for_turn = false;
            *pending_fallback_settlement = None;
            let proposed_plan = pending_proposed_plan.take();
            let usage_evt = usage_tracker.finalize_turn(params);
            if !is_historical_recovery && let Some(usage_evt) = usage_evt {
                let _ = evt_tx.send(usage_evt).await;
            }
            let status_str = params
                .pointer("/turn/status")
                .and_then(|v| v.as_str())
                .unwrap_or("completed");
            let subagent_terminal = match status_str {
                "failed" => ProviderSubagentStatus::Failed,
                "interrupted" => ProviderSubagentStatus::Canceled,
                _ => ProviderSubagentStatus::Completed,
            };
            collab_subagents
                .settle_all_running(subagent_terminal, evt_tx)
                .await;
            if status_str == "failed" {
                let err_msg = params
                    .pointer("/turn/error/message")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Codex turn failed")
                    .to_string();
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                        message: err_msg,
                        recoverable: true,
                    }))
                    .await;
            } else if status_str == "completed"
                && matches!(mode, SessionMode::Plan)
                && let Some(plan_markdown) = proposed_plan
            {
                let req_id = pending_synthetic_plan_gate
                    .clone()
                    .unwrap_or_else(|| format!("cplan_{}", uuid::Uuid::new_v4().simple()));
                *pending_synthetic_plan_gate = Some(req_id.clone());
                if !pending_gate_order.contains(&req_id) {
                    pending_gate_order.push_back(req_id.clone());
                }
                let plan_title = orbit_protocol::extract_plan_title(&plan_markdown);
                let title = plan_title
                    .clone()
                    .unwrap_or_else(|| "Review implementation plan".to_string());
                let payload = orbit_protocol::PlanApprovalPayload {
                    plan_markdown: plan_markdown.clone(),
                    plan_title,
                    plan_file_path: None,
                    summary: None,
                    plan_file_backed: false,
                    allowed_prompts: Vec::new(),
                    source: Some("codex_plan".to_string()),
                };
                let _ = evt_tx
                    .send(DriverEvent::PermissionRouteRegistered {
                        request_id: req_id.clone(),
                        provider_rpc_id_json: "null".to_string(),
                        provider_routing_json: json!({ "synthetic_plan": true }).to_string(),
                    })
                    .await;
                let _ = evt_tx
                    .send(DriverEvent::PermissionRequest {
                        request_id: req_id.clone(),
                        title,
                        detail: ToolCallDetail::Generic {
                            tool_name: "ExitPlanMode".into(),
                            arguments_json: json!({ "plan": plan_markdown }).to_string(),
                        },
                        allowed_decisions: vec!["allow".into(), "deny".into()],
                        plan_approval: Some(payload),
                    })
                    .await;
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(
                        AgentStatus::AwaitingPermission {
                            turn_id: completed_turn_id,
                            request_id: req_id,
                        },
                    ))
                    .await;
            } else {
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                    .await;
            }
            return CodexNotificationOutcome::TurnCompleted;
        }
        _ => {}
    }
    CodexNotificationOutcome::Continue
}
