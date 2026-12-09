//! Antigravity maintenance pass, foreground/post-turn background-task reconciliation,
//! wakeup/settle orchestration, undelivered cancellations, and self-healing dispatch.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use chrono::Utc;
use orbit_protocol::{
    AgentMessageDeliveryStatus, AgentStatus, BackgroundTaskInfo, ProviderSubagentStatus,
    QuestionItem, ToolCallDetail, ToolCallStatus,
};
use tokio::sync::mpsc;
use tracing::{info, warn};

use super::*;
use crate::agy_watcher::AgyWatchHandle;
use crate::attachments::AcpPromptMediaCaps;
use crate::driver::{
    DriverEvent, QueuedDriverPrompt, RpcId, emit_dropped_queued_prompts, emit_prompt_delivery,
};

pub(super) async fn settle_cancelled_turn_resources(
    bg_tracker: &mut BackgroundTaskTracker,
    wakeup_tools: &mut WakeupToolRegistry,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let mut settlements: Vec<(String, ToolCallStatus)> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    for cid in bg_tracker.drain_and_finish_call_ids() {
        let _ = wakeup_tools.finish_tool(&cid, ToolCallStatus::Failed);
        if seen.insert(cid.clone()) {
            settlements.push((cid, ToolCallStatus::Failed));
        }
    }
    for (cid, _, _) in wakeup_tools.settle_open_tools(&HashSet::new()) {
        if seen.insert(cid.clone()) {
            settlements.push((cid, ToolCallStatus::Failed));
        }
    }
    if !settlements.is_empty() {
        let _ = evt_tx
            .send(DriverEvent::ReconcileBackgroundTasks(settlements))
            .await;
    }
    cancel_agy_subagent_monitors(None, subagent_monitors, evt_tx).await;
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn apply_foreground_bg_deltas(
    parent_agent_id: &str,
    bg_deltas: Vec<BgTaskDelta>,
    wakeup_tools: &mut WakeupToolRegistry,
    bg_tracker: &mut BackgroundTaskTracker,
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    apply_foreground_bg_deltas_with_mode(
        parent_agent_id,
        bg_deltas,
        false,
        false,
        false,
        wakeup_tools,
        bg_tracker,
        tool_cache,
        subagent_monitors,
        evt_tx,
    )
    .await;
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn apply_foreground_bg_deltas_with_mode(
    parent_agent_id: &str,
    bg_deltas: Vec<BgTaskDelta>,
    reconcile_in_place_only: bool,
    turn_cancelled: bool,
    defer_unmatched_synth: bool,
    wakeup_tools: &mut WakeupToolRegistry,
    bg_tracker: &mut BackgroundTaskTracker,
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let mut in_place_settlements: Vec<(String, ToolCallStatus)> = Vec::new();
    for delta in bg_deltas {
        match delta {
            BgTaskDelta::Started {
                task_id,
                call_id,
                description,
                log_path,
                expires_at,
                command,
                ..
            } => {
                if bg_tracker.is_finished(&task_id) {
                    continue;
                }
                let bg_info = BackgroundTaskInfo {
                    task_id: Some(task_id.clone()),
                    label: description.clone(),
                    log_path: log_path.clone(),
                };
                let resolved_cid = call_id
                    .or_else(|| bg_tracker.call_id_for(&task_id).map(ToOwned::to_owned))
                    .or_else(|| {
                        wakeup_tools.find_matching_call_id_for_bg_task(
                            description.as_deref(),
                            command.as_deref(),
                        )
                    });
                if reconcile_in_place_only {
                    if let Some(cid) = resolved_cid {
                        let _ = wakeup_tools.mark_background_task(&cid, bg_info.clone());
                        bg_tracker.record_started_with_expiry(
                            task_id,
                            Some(cid),
                            log_path,
                            Some(bg_info),
                            expires_at,
                        );
                    } else if !turn_cancelled {
                        bg_tracker.record_started_with_expiry(
                            task_id,
                            None,
                            log_path,
                            Some(bg_info),
                            expires_at,
                        );
                    }
                    continue;
                }
                if resolved_cid.is_none() && defer_unmatched_synth {
                    bg_tracker.defer_unbound_bg_task(
                        task_id,
                        description,
                        command,
                        log_path,
                        bg_info,
                        expires_at,
                        Instant::now(),
                    );
                    continue;
                }
                let (final_cid, emit_detail, emit_bg_info) = if let Some(cid) = resolved_cid {
                    match wakeup_tools.mark_background_task(&cid, bg_info.clone()) {
                        Some((det, merged_bg, true)) => (cid, Some(det), merged_bg),
                        Some((_, merged_bg, false)) => (cid, None, merged_bg),
                        None => (cid, None, bg_info.clone()),
                    }
                } else {
                    let synth_id = format!("bg_task_{}", sanitize_bg_task_id(&task_id));
                    let desc_text = command
                        .or_else(|| description.clone())
                        .unwrap_or_else(|| "Background task".to_string());
                    let is_schedule_bg = is_schedule_bg_task_description(description.as_deref());
                    let det = if is_schedule_bg {
                        ToolCallDetail::Generic {
                            tool_name: "schedule".to_string(),
                            arguments_json: desc_text,
                        }
                    } else {
                        ToolCallDetail::Shell {
                            command: desc_text,
                            cwd: None,
                            exit_code: None,
                            output_preview: None,
                        }
                    };
                    wakeup_tools.register_synthetic_bg_task(
                        &synth_id,
                        det.clone(),
                        bg_info.clone(),
                    );
                    (synth_id, Some(det), bg_info.clone())
                };
                bg_tracker.record_started_with_expiry(
                    task_id,
                    Some(final_cid.clone()),
                    log_path,
                    Some(emit_bg_info.clone()),
                    expires_at,
                );
                if let Some(detail) = emit_detail {
                    tool_cache.insert(final_cid.clone(), detail.clone());
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: final_cid,
                            status: ToolCallStatus::Running,
                            detail,
                            background_task: Some(emit_bg_info),
                        })
                        .await;
                }
            }
            BgTaskDelta::Completed { task_id, canceled } => {
                if let Some(info) = bg_tracker.remove(&task_id)
                    && let Some(ref cid) = info.call_id
                {
                    tool_cache.complete(cid);
                    let final_st = if canceled {
                        ToolCallStatus::Failed
                    } else {
                        ToolCallStatus::Completed
                    };
                    if let Some((detail, bg_info)) = wakeup_tools.finish_tool(cid, final_st) {
                        if reconcile_in_place_only {
                            in_place_settlements.push((cid.clone(), final_st));
                        } else {
                            let _ = evt_tx
                                .send(DriverEvent::ToolCall {
                                    call_id: cid.clone(),
                                    status: final_st,
                                    detail,
                                    background_task: bg_info,
                                })
                                .await;
                        }
                    } else if reconcile_in_place_only {
                        in_place_settlements.push((cid.clone(), final_st));
                    }
                }
            }
            BgTaskDelta::SubagentSpawned {
                subagent_id,
                role,
                prompt_preview,
            } => {
                let data_dir_opt = wakeup_tools.agy_data_dir.clone();
                register_agy_subagent_monitor_in_dir(
                    parent_agent_id,
                    &subagent_id,
                    &role,
                    &prompt_preview,
                    false,
                    turn_cancelled,
                    data_dir_opt.as_deref(),
                    subagent_monitors,
                    evt_tx,
                )
                .await;
            }
            BgTaskDelta::SubagentMessaged { subagent_id } => {
                if !turn_cancelled {
                    resume_agy_subagent_monitor(&subagent_id, subagent_monitors, evt_tx).await;
                }
            }
            BgTaskDelta::SubagentsCanceled { ids } => {
                cancel_agy_subagent_monitors(ids.as_deref(), subagent_monitors, evt_tx).await;
            }
            BgTaskDelta::WakeupActivity => {}
            BgTaskDelta::Compacted { manual } => {
                let _ = evt_tx
                    .send(DriverEvent::Notice {
                        level: "compaction".into(),
                        message: if manual {
                            "Context compacted".into()
                        } else {
                            "Context compacted automatically".into()
                        },
                    })
                    .await;
            }
        }
    }
    if !in_place_settlements.is_empty() {
        let _ = evt_tx
            .send(DriverEvent::ReconcileBackgroundTasks(in_place_settlements))
            .await;
    }
}

pub(super) fn is_foreground_activity_acp_update(update_kind: &str) -> bool {
    matches!(
        update_kind,
        "agent_message_chunk" | "agent_thought_chunk" | "tool_call" | "plan"
    )
}

pub(super) async fn reap_and_settle_expired_timers(
    bg_tracker: &mut BackgroundTaskTracker,
    wakeup_tools: &mut WakeupToolRegistry,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> bool {
    let expired_timers = bg_tracker.reap_expired_timers(Utc::now());
    if expired_timers.is_empty() {
        return false;
    }
    for info in expired_timers {
        if let Some(ref cid) = info.call_id
            && let Some((detail, bg_info)) =
                wakeup_tools.finish_tool(cid, ToolCallStatus::Completed)
        {
            let _ = evt_tx
                .send(DriverEvent::ToolCall {
                    call_id: cid.clone(),
                    status: ToolCallStatus::Completed,
                    detail,
                    background_task: bg_info,
                })
                .await;
        }
    }
    true
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn wake_from_foreground_bg_wait(
    foreground_bg_wait: &mut bool,
    autonomous_turn_id: &mut Option<String>,
    last_foreground_wait_label: &mut Option<String>,
    autonomous_waiting_source: &mut Option<String>,
    active_turn_id: &Option<String>,
    transcript_monitor: &mut AgyTranscriptMonitor,
    evt_tx: &mpsc::Sender<DriverEvent>,
    emit_running: bool,
    reset_transcript_settle: bool,
) {
    if !*foreground_bg_wait {
        return;
    }
    *foreground_bg_wait = false;
    *autonomous_turn_id = None;
    *last_foreground_wait_label = None;
    *autonomous_waiting_source = None;
    if reset_transcript_settle {
        transcript_monitor.reset_foreground_settle_state();
    }
    if emit_running && let Some(tid) = active_turn_id {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                turn_id: tid.clone(),
            }))
            .await;
    }
}

pub(super) fn is_active_agy_wakeup(
    autonomous_turn_id: &Option<String>,
    transcript_monitor: &AgyTranscriptMonitor,
) -> bool {
    autonomous_turn_id
        .as_deref()
        .is_some_and(|id| !id.starts_with("bgwait_"))
        || transcript_monitor.in_wakeup
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn emit_agy_post_gate_status(
    pending_perms: &HashMap<String, PendingPerm>,
    pending_elicits: &HashMap<String, PendingElicitation>,
    pending_gate_order: &mut VecDeque<String>,
    active_turn_id: &Option<String>,
    autonomous_turn_id: &Option<String>,
    autonomous_wakeup_source: Option<&str>,
    bg_tracker: &BackgroundTaskTracker,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    while let Some(front) = pending_gate_order.front() {
        if pending_perms.contains_key(front) || pending_elicits.contains_key(front) {
            break;
        }
        pending_gate_order.pop_front();
    }
    let next_req_id = pending_gate_order
        .front()
        .cloned()
        .or_else(|| pending_perms.keys().next().cloned())
        .or_else(|| pending_elicits.keys().next().cloned());
    if let Some(req_id) = next_req_id {
        let turn_id = active_turn_id
            .clone()
            .or_else(|| autonomous_turn_id.clone())
            .unwrap_or_default();
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(
                AgentStatus::AwaitingPermission {
                    turn_id,
                    request_id: req_id,
                },
            ))
            .await;
    } else if let Some(tid) = active_turn_id {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                turn_id: tid.clone(),
            }))
            .await;
    } else if let Some(wake_tid) = autonomous_turn_id {
        let source = if wake_tid.starts_with("bgwait_") {
            bg_tracker.waiting_source_label()
        } else {
            autonomous_wakeup_source
                .unwrap_or("background_task")
                .to_string()
        };
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                turn_id: wake_tid.clone(),
                source,
            }))
            .await;
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn flush_agy_wakeup_steps_before_steer(
    parent_agent_id: &str,
    session_id: &str,
    agy_data_dir: &Path,
    transcript_monitor: &mut AgyTranscriptMonitor,
    wakeup_tools: &mut WakeupToolRegistry,
    replay_filter: &mut PostWakeupAcpReplayFilter,
    bg_tracker: &mut BackgroundTaskTracker,
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    consecutive_self_heals: &mut u32,
    autonomous_turn_id: &mut Option<String>,
    autonomous_wakeup_source: &mut Option<String>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    for wake_ev in transcript_monitor.poll_post_turn_wakeup_async().await {
        match wake_ev {
            WakeupStep::Started { .. } | WakeupStep::UserMessage { .. } => {}
            WakeupStep::BackgroundTaskStarted {
                task_id,
                call_id,
                description,
                log_path,
                expires_at,
                command,
            } => {
                wakeup_tools.mark_wakeup_generation();
                replay_filter.mark_wakeup_activity();
                let bg_info = BackgroundTaskInfo {
                    task_id: Some(task_id.clone()),
                    label: description.clone(),
                    log_path: log_path.clone(),
                };
                let canon_cid = call_id
                    .map(|cid| wakeup_tools.canonical_id_for_wakeup(&cid).to_string())
                    .or_else(|| bg_tracker.call_id_for(&task_id).map(ToOwned::to_owned))
                    .or_else(|| {
                        wakeup_tools.find_matching_call_id_for_bg_task(
                            description.as_deref(),
                            command.as_deref(),
                        )
                    });
                if let Some(ref cid) = canon_cid {
                    wakeup_tools.mark_background_task(cid, bg_info.clone());
                }
                bg_tracker.record_started_with_expiry(
                    task_id,
                    canon_cid,
                    log_path,
                    Some(bg_info),
                    expires_at,
                );
            }
            WakeupStep::BackgroundTaskCompleted { task_id, canceled } => {
                if let Some(info) = bg_tracker.remove(&task_id)
                    && let Some(ref cid) = info.call_id
                {
                    tool_cache.complete(cid);
                    let final_st = if canceled {
                        ToolCallStatus::Failed
                    } else {
                        ToolCallStatus::Completed
                    };
                    if let Some((detail, bg_info)) = wakeup_tools.finish_tool(cid, final_st) {
                        let _ = evt_tx
                            .send(DriverEvent::ToolCall {
                                call_id: cid.clone(),
                                status: final_st,
                                detail,
                                background_task: bg_info,
                            })
                            .await;
                    }
                }
                if !canceled {
                    *consecutive_self_heals = 0;
                }
            }
            WakeupStep::Thinking { id, text } => {
                replay_filter.record_wakeup_thinking(&id, &text);
                let _ = evt_tx
                    .send(DriverEvent::ThinkingText { item_id: id, text })
                    .await;
            }
            WakeupStep::Message { id, text } => {
                replay_filter.record_wakeup_message(&text);
                let _ = evt_tx
                    .send(DriverEvent::AssistantText {
                        item_id: id,
                        text,
                        streaming: false,
                    })
                    .await;
            }
            WakeupStep::Tool {
                call_id,
                status,
                detail,
            } => {
                wakeup_tools.mark_wakeup_generation();
                replay_filter.mark_wakeup_activity();
                if let WakeupToolResolution::Emit {
                    call_id: canon_id,
                    status: emit_status,
                    detail: emit_detail,
                    background_task,
                } = wakeup_tools.resolve_wakeup_tool(&call_id, status, detail)
                {
                    if let ToolCallDetail::Subagent {
                        child_agent_id: Some(ref child_conv_id),
                        ref role,
                        ref prompt_preview,
                    } = emit_detail
                    {
                        if emit_status == ToolCallStatus::Failed {
                            fail_agy_subagent_monitor(child_conv_id, subagent_monitors, evt_tx)
                                .await;
                        } else {
                            register_agy_subagent_monitor_in_dir(
                                parent_agent_id,
                                child_conv_id,
                                role,
                                prompt_preview,
                                false,
                                false,
                                Some(agy_data_dir),
                                subagent_monitors,
                                evt_tx,
                            )
                            .await;
                        }
                    } else if let Some(recipient_id) =
                        extract_send_message_recipient_from_detail(&emit_detail)
                    {
                        resume_agy_subagent_monitor(&recipient_id, subagent_monitors, evt_tx).await;
                    }
                    if matches!(
                        emit_status,
                        ToolCallStatus::Completed | ToolCallStatus::Failed
                    ) {
                        tool_cache.complete(&canon_id);
                    } else {
                        tool_cache.insert(canon_id.clone(), emit_detail.clone());
                    }
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: canon_id,
                            status: emit_status,
                            detail: emit_detail,
                            background_task,
                        })
                        .await;
                }
            }
            WakeupStep::SubagentSpawned {
                subagent_id,
                role,
                prompt_preview,
            } => {
                register_agy_subagent_monitor_in_dir(
                    parent_agent_id,
                    &subagent_id,
                    &role,
                    &prompt_preview,
                    false,
                    false,
                    Some(agy_data_dir),
                    subagent_monitors,
                    evt_tx,
                )
                .await;
            }
            WakeupStep::SubagentMessaged { subagent_id } => {
                resume_agy_subagent_monitor(&subagent_id, subagent_monitors, evt_tx).await;
            }
            WakeupStep::SubagentsCanceled { ids } => {
                cancel_agy_subagent_monitors(ids.as_deref(), subagent_monitors, evt_tx).await;
            }
            WakeupStep::Notice { level, message, .. } => {
                if level != "info" {
                    warn!(
                        agent_id = %parent_agent_id,
                        session_id = %session_id,
                        level = %level,
                        notice = %message,
                        "Antigravity post-turn wakeup reported runtime notice"
                    );
                }
                let _ = evt_tx.send(DriverEvent::Notice { level, message }).await;
            }
            WakeupStep::Settled | WakeupStep::Failed { .. } => {
                let active_bg_calls = bg_tracker.active_call_ids();
                let final_st = if matches!(wake_ev, WakeupStep::Failed { .. }) {
                    ToolCallStatus::Failed
                } else {
                    ToolCallStatus::Completed
                };
                for (cid, detail, bg_info) in wakeup_tools.settle_open_tools(&active_bg_calls) {
                    tool_cache.complete(&cid);
                    let _ = evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: cid,
                            status: final_st,
                            detail,
                            background_task: bg_info,
                        })
                        .await;
                }
            }
        }
    }
    transcript_monitor.emit_pending_usage(evt_tx).await;
    transcript_monitor.in_wakeup = transcript_monitor.always_active;
    *autonomous_turn_id = None;
    *autonomous_wakeup_source = None;
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn materialize_due_unbound_bg_tasks(
    parent_agent_id: &str,
    force_all: bool,
    reconcile_in_place_only: bool,
    wakeup_tools: &mut WakeupToolRegistry,
    bg_tracker: &mut BackgroundTaskTracker,
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let due = bg_tracker.take_due_unbound_bg_tasks(Instant::now(), force_all);
    if due.is_empty() {
        return;
    }
    let deltas = due
        .into_iter()
        .map(|item| BgTaskDelta::Started {
            task_id: item.task_id,
            call_id: None,
            description: item.description,
            log_path: item.log_path,
            expires_at: item.expires_at,
            created_at: None,
            is_recurring: false,
            command: item.command,
        })
        .collect();
    apply_foreground_bg_deltas_with_mode(
        parent_agent_id,
        deltas,
        reconcile_in_place_only,
        false,
        false,
        wakeup_tools,
        bg_tracker,
        tool_cache,
        subagent_monitors,
        evt_tx,
    )
    .await;
}

pub(super) async fn cancel_pending_agy_perms_and_elicits(
    shim: &orbit_shim::ShimClient,
    pending_perms: &mut HashMap<String, PendingPerm>,
    pending_elicits: &mut HashMap<String, PendingElicitation>,
    pending_gate_order: &mut VecDeque<String>,
    last_ask_question_raw: &mut Option<Vec<QuestionItem>>,
) {
    pending_gate_order.clear();
    for (_, p) in pending_perms.drain() {
        let resp = json!({
            "jsonrpc": "2.0",
            "id": p.rpc_id,
            "result": {
                "outcome": {
                    "outcome": "cancelled"
                }
            }
        })
        .to_string();
        let _ = shim.write_stdin_line(resp).await;
    }
    for (_, el) in pending_elicits.drain() {
        let resp = json!({
            "jsonrpc": "2.0",
            "id": el.rpc_id,
            "result": {
                "action": "cancel"
            }
        })
        .to_string();
        let _ = shim.write_stdin_line(resp).await;
    }
    *last_ask_question_raw = None;
}

#[allow(clippy::too_many_arguments)]
pub(super) fn compute_agy_next_wake_deadline(
    brain_watch: &AgyWatchHandle,
    last_maintenance_poll: Instant,
    transcript_monitor: &AgyTranscriptMonitor,
    subagent_monitors: &HashMap<String, AgySubagentMonitorEntry>,
    bg_tracker: &BackgroundTaskTracker,
    pending_self_heal: Option<&PendingSelfHeal>,
    active_turn_id: Option<&str>,
    autonomous_turn_id: Option<&str>,
    foreground_bg_wait: bool,
    last_acp_update_at: Option<Instant>,
) -> Option<tokio::time::Instant> {
    let now = Instant::now();
    let mut earliest: Option<Instant> = None;
    let mut push_deadline = |d: Instant| {
        earliest = Some(match earliest {
            Some(prev) => prev.min(d),
            None => d,
        });
    };

    if let Some(d) = transcript_monitor.next_deadline(now) {
        push_deadline(d);
    }
    if active_turn_id.is_some()
        && !foreground_bg_wait
        && bg_tracker.has_blocking_tasks()
        && let Some(d) = transcript_monitor.next_foreground_bg_wait_deadline(last_acp_update_at)
    {
        push_deadline(d);
    }
    for entry in subagent_monitors.values() {
        if let Some(d) = entry.monitor.next_deadline(now) {
            push_deadline(d);
        }
    }
    if let Some(d) = bg_tracker.next_timer_expiry_instant(Utc::now(), now) {
        push_deadline(d);
    }
    if let Some(d) = bg_tracker.next_unbound_synth_instant() {
        push_deadline(d);
    }
    if let Some(heal) = pending_self_heal {
        push_deadline(heal.detected_at + SELF_HEAL_GRACE_PERIOD);
    }

    let has_running_subagent = subagent_monitors
        .values()
        .any(|entry| entry.desc.status == ProviderSubagentStatus::Running);
    let is_active = active_turn_id.is_some()
        || autonomous_turn_id.is_some()
        || bg_tracker.has_blocking_tasks()
        || pending_self_heal.is_some()
        || transcript_monitor.in_wakeup
        || has_running_subagent;

    let safety_interval = if !brain_watch.is_healthy() {
        if is_active || transcript_monitor.wakeup_idle_settled {
            Some(UNHEALTHY_WATCH_FALLBACK)
        } else {
            Some(UNHEALTHY_IDLE_FALLBACK)
        }
    } else if is_active {
        Some(ACTIVE_WATCH_SAFETY_NET)
    } else {
        None
    };

    if let Some(iv) = safety_interval {
        push_deadline((last_maintenance_poll + iv).max(now + Duration::from_millis(20)));
    }

    earliest.map(|d| tokio::time::Instant::now() + d.saturating_duration_since(now))
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn dispatch_concurrent_prompt_from_bg_wait(
    next_q: QueuedDriverPrompt,
    session_id: &str,
    attachments_dir: Option<&Path>,
    prompt_media_caps: AcpPromptMediaCaps,
    shim: &orbit_shim::ShimClient,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    active_turn_id: &mut Option<String>,
    active_prompt_rpc_key: &mut Option<String>,
    reattached_turn_in_flight: &mut bool,
    superseded_prompt_rpcs: &mut VecDeque<SupersededAgyPrompt>,
    concurrently_dispatched_rpc_keys: &mut HashSet<String>,
    busy_retry_counts: &mut HashMap<String, u32>,
    autonomous_turn_id: &mut Option<String>,
    autonomous_wakeup_source: &mut Option<String>,
    autonomous_waiting_source: &mut Option<String>,
    foreground_bg_wait: &mut bool,
    last_foreground_wait_label: &mut Option<String>,
    last_acp_update_at: &mut Option<Instant>,
    pending_interrupt_replacement: &mut Option<QueuedDriverPrompt>,
    pending_human_steers: &mut VecDeque<QueuedDriverPrompt>,
    pending_prompts: &mut VecDeque<QueuedDriverPrompt>,
    uncertain_prompts: Option<&mut crate::driver::UncertainPromptTracker>,
    last_dispatched_prompt: &mut Option<QueuedDriverPrompt>,
    inject_handoff_on_next_prompt: &mut bool,
    pending_handoff_context: &mut Option<String>,
    pending_interrupted_reply_handoff: &mut Option<String>,
    active_turn_message_ids: &mut Vec<String>,
    transcript_monitor: &mut AgyTranscriptMonitor,
    wakeup_tools: &mut WakeupToolRegistry,
    replay_filter: &mut PostWakeupAcpReplayFilter,
    seg_state: &mut AgyStreamSegmentState,
    last_ask_question_raw: &mut Option<Vec<QuestionItem>>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> Result<(), ()> {
    flush_replay_buffers_to_stream(replay_filter, seg_state, evt_tx).await;
    replay_filter.clear_all();
    wakeup_tools.clear_replay_generation();
    *foreground_bg_wait = false;
    *autonomous_turn_id = None;
    *autonomous_wakeup_source = None;
    *autonomous_waiting_source = None;
    *last_foreground_wait_label = None;
    *last_acp_update_at = None;
    transcript_monitor.reset_foreground_settle_state();
    finalize_agy_stream_segments(seg_state, evt_tx).await;
    let prev_tid = active_turn_id.take();
    let prev_msg_ids = std::mem::take(active_turn_message_ids);
    let prev_dispatched = last_dispatched_prompt.take();
    if let Some(prev_rpc_key) = active_prompt_rpc_key.take() {
        superseded_prompt_rpcs.push_back(SupersededAgyPrompt {
            rpc_key: prev_rpc_key,
            turn_id: prev_tid,
            message_ids: prev_msg_ids,
            dispatched_prompt: prev_dispatched,
        });
    } else {
        *reattached_turn_in_flight = false;
        if let Some(ref tid) = prev_tid
            && !prev_msg_ids.is_empty()
        {
            emit_prompt_delivery(
                evt_tx,
                tid,
                &prev_msg_ids,
                AgentMessageDeliveryStatus::Settled,
                None,
            )
            .await;
        }
    }
    let with_handoff = if *inject_handoff_on_next_prompt {
        *inject_handoff_on_next_prompt = false;
        prepend_handoff_context(pending_handoff_context.take(), &next_q.prompt)
    } else {
        next_q.prompt.clone()
    };
    let next_prompt =
        prepend_interrupted_reply_handoff(pending_interrupted_reply_handoff.take(), &with_handoff);
    let (dispatch_shim_key, emit_activated_msg) =
        derive_queued_drain_shim_key(&next_q, busy_retry_counts);
    let mut attempted_rpc_id: Option<i64> = None;
    *active_turn_message_ids = next_q.message_ids.clone();
    *last_dispatched_prompt = Some(QueuedDriverPrompt {
        turn_id: next_q.turn_id.clone(),
        prompt: next_prompt.clone(),
        message_ids: next_q.message_ids,
        message_id: next_q.message_id.clone(),
    });
    if let Err(err) = dispatch_agy_prompt_inner(
        shim,
        session_id,
        attachments_dir,
        prompt_media_caps,
        next_rpc_id,
        rpc_registry,
        active_turn_id,
        active_prompt_rpc_key,
        autonomous_turn_id,
        autonomous_waiting_source,
        transcript_monitor,
        replay_filter,
        seg_state,
        last_ask_question_raw,
        evt_tx,
        next_q.turn_id.clone(),
        next_prompt.clone(),
        dispatch_shim_key.clone(),
        emit_activated_msg,
        None,
        None,
        Some(&mut attempted_rpc_id),
    )
    .await
    {
        let dropped = std::mem::take(active_turn_message_ids);
        *last_dispatched_prompt = None;
        if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
            if let Some(uncertain) = uncertain_prompts {
                uncertain.record(crate::driver::UncertainPromptDispatch {
                    turn_id: next_q.turn_id.clone(),
                    message_id: dispatch_shim_key,
                    prompt: next_prompt,
                    message_ids: dropped,
                    rpc_key: attempted_rpc_id.map(|id| RpcId::Num(id).as_key()),
                    rpc_u64: attempted_rpc_id.and_then(|id| u64::try_from(id).ok()),
                    is_mid_turn_inject: false,
                    codex_next_had_plan_collab: false,
                });
            }
            return Ok(());
        }
        emit_prompt_delivery(
            evt_tx,
            &next_q.turn_id,
            &dropped,
            AgentMessageDeliveryStatus::Dropped,
            None,
        )
        .await;
        if matches!(err, orbit_shim::ShimError::ChannelClosed) {
            while let Some(sup) = superseded_prompt_rpcs.pop_front() {
                if let Some(ref tid) = sup.turn_id
                    && !sup.message_ids.is_empty()
                {
                    emit_prompt_delivery(
                        evt_tx,
                        tid,
                        &sup.message_ids,
                        AgentMessageDeliveryStatus::Dropped,
                        None,
                    )
                    .await;
                }
            }
            emit_dropped_queued_prompts(evt_tx, None, pending_human_steers).await;
            emit_dropped_queued_prompts(
                evt_tx,
                pending_interrupt_replacement.take(),
                pending_prompts,
            )
            .await;
            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
            return Err(());
        }
        return Ok(());
    }
    if let Some(ref new_rpc_key) = *active_prompt_rpc_key {
        concurrently_dispatched_rpc_keys.insert(new_rpc_key.clone());
    }
    emit_prompt_delivery(
        evt_tx,
        &next_q.turn_id,
        active_turn_message_ids,
        AgentMessageDeliveryStatus::Dispatched,
        None,
    )
    .await;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_agy_maintenance_pass(
    agent_id: &str,
    session_id: &str,
    attachments_dir: Option<&Path>,
    prompt_media_caps: AcpPromptMediaCaps,
    agy_data_dir: &Path,
    shim: &orbit_shim::ShimClient,
    next_rpc_id: &mut i64,
    rpc_registry: &mut crate::driver::SessionRpcRegistry,
    active_turn_id: &mut Option<String>,
    active_prompt_rpc_key: &mut Option<String>,
    reattached_turn_in_flight: &mut bool,
    superseded_prompt_rpcs: &mut VecDeque<SupersededAgyPrompt>,
    concurrently_dispatched_rpc_keys: &mut HashSet<String>,
    busy_retry_counts: &mut HashMap<String, u32>,
    autonomous_turn_id: &mut Option<String>,
    autonomous_wakeup_source: &mut Option<String>,
    autonomous_waiting_source: &mut Option<String>,
    foreground_bg_wait: &mut bool,
    last_foreground_wait_label: &mut Option<String>,
    last_acp_update_at: &mut Option<Instant>,
    pending_perms: &mut HashMap<String, PendingPerm>,
    pending_plan_mode_switches: &mut HashMap<String, PendingAgyPlanModeSwitch>,
    pending_elicits: &mut HashMap<String, PendingElicitation>,
    pending_gate_order: &mut VecDeque<String>,
    pending_interrupt_replacement: &mut Option<QueuedDriverPrompt>,
    pending_human_steers: &mut VecDeque<QueuedDriverPrompt>,
    pending_prompts: &mut VecDeque<QueuedDriverPrompt>,
    uncertain_prompts: Option<&mut crate::driver::UncertainPromptTracker>,
    last_dispatched_prompt: &mut Option<QueuedDriverPrompt>,
    inject_handoff_on_next_prompt: &mut bool,
    pending_handoff_context: &mut Option<String>,
    pending_interrupted_reply_handoff: &mut Option<String>,
    active_turn_message_ids: &mut Vec<String>,
    transcript_monitor: &mut AgyTranscriptMonitor,
    wakeup_tools: &mut WakeupToolRegistry,
    replay_filter: &mut PostWakeupAcpReplayFilter,
    bg_tracker: &mut BackgroundTaskTracker,
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    subagent_monitors: &mut HashMap<String, AgySubagentMonitorEntry>,
    brain_watch: &mut AgyWatchHandle,
    seg_state: &mut AgyStreamSegmentState,
    last_ask_question_raw: &mut Option<Vec<QuestionItem>>,
    pending_self_heal: &mut Option<PendingSelfHeal>,
    consecutive_self_heals: &mut u32,
    cancelling_active_turn: bool,
    user_interrupted: bool,
    current_base_model: Option<&str>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> Result<(), ()> {
    // Poll native Antigravity subagent transcripts for read-only Subagents Track timelines.
    // Non-Running subagents are checked cheaply via `has_unconsumed_growth()` so resumed
    // subagents (e.g. via `send_message` or after reconnect/compaction) self-heal back to
    // `Running` and stream follow-up turns automatically; settled terminal entries are then
    // evicted by TTL/cap so dead historical subagents never accumulate `stat()` overhead or RAM.
    for (sub_id, entry) in subagent_monitors.iter_mut() {
        if entry.desc.status != ProviderSubagentStatus::Running
            && !entry.monitor.has_unconsumed_growth()
        {
            continue;
        }
        poll_agy_subagent_monitor(sub_id, entry, evt_tx).await;
    }
    prune_terminal_subagent_monitors_default(subagent_monitors);

    // Surface newly spawned subagents & background tasks even while foreground turn runs
    // continuously without emitting assistant prose, and monitor post-turn wakeups when idle.
    if !cancelling_active_turn {
        if active_turn_id.is_some() {
            let bg_deltas = transcript_monitor.poll_foreground_bg_deltas_async().await;
            transcript_monitor
                .emit_live_context_telemetry(current_base_model, evt_tx)
                .await;
            let had_wakeup_activity = bg_deltas
                .iter()
                .any(|d| matches!(d, BgTaskDelta::WakeupActivity));
            if !bg_deltas.is_empty() {
                apply_foreground_bg_deltas_with_mode(
                    agent_id,
                    bg_deltas,
                    false,
                    false,
                    true,
                    wakeup_tools,
                    bg_tracker,
                    tool_cache,
                    subagent_monitors,
                    evt_tx,
                )
                .await;
            }
            materialize_due_unbound_bg_tasks(
                agent_id,
                false,
                false,
                wakeup_tools,
                bg_tracker,
                tool_cache,
                subagent_monitors,
                evt_tx,
            )
            .await;
            let _ = reap_and_settle_expired_timers(bg_tracker, wakeup_tools, evt_tx).await;
            if *foreground_bg_wait {
                if had_wakeup_activity || !bg_tracker.has_blocking_tasks() {
                    wake_from_foreground_bg_wait(
                        foreground_bg_wait,
                        autonomous_turn_id,
                        last_foreground_wait_label,
                        autonomous_waiting_source,
                        active_turn_id,
                        transcript_monitor,
                        evt_tx,
                        true,
                        !had_wakeup_activity,
                    )
                    .await;
                } else if pending_perms.is_empty()
                    && pending_elicits.is_empty()
                    && pending_interrupt_replacement.is_none()
                    && uncertain_prompts.as_deref().is_none_or(|u| u.is_empty())
                    && let Some(next_q) = pending_human_steers
                        .pop_front()
                        .or_else(|| pending_prompts.pop_front())
                {
                    dispatch_concurrent_prompt_from_bg_wait(
                        next_q,
                        session_id,
                        attachments_dir,
                        prompt_media_caps,
                        shim,
                        next_rpc_id,
                        rpc_registry,
                        active_turn_id,
                        active_prompt_rpc_key,
                        reattached_turn_in_flight,
                        superseded_prompt_rpcs,
                        concurrently_dispatched_rpc_keys,
                        busy_retry_counts,
                        autonomous_turn_id,
                        autonomous_wakeup_source,
                        autonomous_waiting_source,
                        foreground_bg_wait,
                        last_foreground_wait_label,
                        last_acp_update_at,
                        pending_interrupt_replacement,
                        pending_human_steers,
                        pending_prompts,
                        uncertain_prompts,
                        last_dispatched_prompt,
                        inject_handoff_on_next_prompt,
                        pending_handoff_context,
                        pending_interrupted_reply_handoff,
                        active_turn_message_ids,
                        transcript_monitor,
                        wakeup_tools,
                        replay_filter,
                        seg_state,
                        last_ask_question_raw,
                        evt_tx,
                    )
                    .await?;
                } else if let Some(ref wait_tid) = *autonomous_turn_id {
                    let label = bg_tracker.waiting_source_label();
                    if last_foreground_wait_label.as_deref() != Some(label.as_str()) {
                        *last_foreground_wait_label = Some(label.clone());
                        *autonomous_waiting_source = Some(label.clone());
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                                turn_id: wait_tid.clone(),
                                source: label,
                            }))
                            .await;
                    }
                }
            } else if bg_tracker.has_blocking_tasks()
                && pending_perms.is_empty()
                && pending_elicits.is_empty()
                && pending_interrupt_replacement.is_none()
                && transcript_monitor.foreground_bg_wait_ready(
                    Instant::now(),
                    *last_acp_update_at,
                    wakeup_tools.has_open_non_bg_tools(&bg_tracker.active_call_ids()),
                )
            {
                finalize_agy_stream_segments(seg_state, evt_tx).await;
                seg_state.latest_msg_text = None;
                transcript_monitor.emit_pending_usage(evt_tx).await;
                if let Some(ref tid) = *active_turn_id
                    && !active_turn_message_ids.is_empty()
                {
                    let settled_msg_ids = std::mem::take(active_turn_message_ids);
                    emit_prompt_delivery(
                        evt_tx,
                        tid,
                        &settled_msg_ids,
                        AgentMessageDeliveryStatus::Settled,
                        None,
                    )
                    .await;
                }
                // Before parking in passive `foreground_bg_wait`, drain any queued human steers or
                // pending notifications (`fin_*` / `tmr_*`) via non-destructive concurrent
                // `session/prompt` (zero `session/cancel` so live background tasks survive).
                if uncertain_prompts.as_deref().is_none_or(|u| u.is_empty())
                    && let Some(next_q) = pending_human_steers
                        .pop_front()
                        .or_else(|| pending_prompts.pop_front())
                {
                    dispatch_concurrent_prompt_from_bg_wait(
                        next_q,
                        session_id,
                        attachments_dir,
                        prompt_media_caps,
                        shim,
                        next_rpc_id,
                        rpc_registry,
                        active_turn_id,
                        active_prompt_rpc_key,
                        reattached_turn_in_flight,
                        superseded_prompt_rpcs,
                        concurrently_dispatched_rpc_keys,
                        busy_retry_counts,
                        autonomous_turn_id,
                        autonomous_wakeup_source,
                        autonomous_waiting_source,
                        foreground_bg_wait,
                        last_foreground_wait_label,
                        last_acp_update_at,
                        pending_interrupt_replacement,
                        pending_human_steers,
                        pending_prompts,
                        uncertain_prompts,
                        last_dispatched_prompt,
                        inject_handoff_on_next_prompt,
                        pending_handoff_context,
                        pending_interrupted_reply_handoff,
                        active_turn_message_ids,
                        transcript_monitor,
                        wakeup_tools,
                        replay_filter,
                        seg_state,
                        last_ask_question_raw,
                        evt_tx,
                    )
                    .await?;
                } else {
                    *foreground_bg_wait = true;
                    let wait_tid = format!("bgwait_{}", uuid::Uuid::new_v4().simple());
                    let label = bg_tracker.waiting_source_label();
                    *autonomous_turn_id = Some(wait_tid.clone());
                    *last_foreground_wait_label = Some(label.clone());
                    *autonomous_waiting_source = Some(label.clone());
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                            turn_id: wait_tid,
                            source: label,
                        }))
                        .await;
                }
            }
        } else {
            let wake_steps = transcript_monitor.poll_post_turn_wakeup_async().await;
            transcript_monitor
                .emit_live_context_telemetry(current_base_model, evt_tx)
                .await;
            for wake_ev in wake_steps {
                match wake_ev {
                    WakeupStep::Started { source } => {
                        // Native `agy` wakeup occurred — cancel any staged self-heal!
                        *pending_self_heal = None;
                        *autonomous_waiting_source = None;
                        wakeup_tools.begin_turn();
                        wakeup_tools.mark_wakeup_generation();
                        let tid = format!("wakeup_{}", uuid::Uuid::new_v4().simple());
                        *autonomous_turn_id = Some(tid.clone());
                        *autonomous_wakeup_source = Some(source.clone());
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                                turn_id: tid,
                                source,
                            }))
                            .await;
                    }
                    WakeupStep::BackgroundTaskStarted {
                        task_id,
                        call_id,
                        description,
                        log_path,
                        expires_at,
                        command,
                    } => {
                        wakeup_tools.mark_wakeup_generation();
                        replay_filter.mark_wakeup_activity();
                        let bg_info = BackgroundTaskInfo {
                            task_id: Some(task_id.clone()),
                            label: description.clone(),
                            log_path: log_path.clone(),
                        };
                        let canon_cid = call_id
                            .map(|cid| wakeup_tools.canonical_id_for_wakeup(&cid).to_string())
                            .or_else(|| bg_tracker.call_id_for(&task_id).map(ToOwned::to_owned))
                            .or_else(|| {
                                wakeup_tools.find_matching_call_id_for_bg_task(
                                    description.as_deref(),
                                    command.as_deref(),
                                )
                            });
                        if let Some(ref cid) = canon_cid {
                            wakeup_tools.mark_background_task(cid, bg_info.clone());
                        }
                        bg_tracker.record_started_with_expiry(
                            task_id,
                            canon_cid,
                            log_path,
                            Some(bg_info),
                            expires_at,
                        );
                    }
                    WakeupStep::BackgroundTaskCompleted { task_id, canceled } => {
                        if let Some(info) = bg_tracker.remove(&task_id)
                            && let Some(ref cid) = info.call_id
                        {
                            tool_cache.complete(cid);
                            let final_st = if canceled {
                                ToolCallStatus::Failed
                            } else {
                                ToolCallStatus::Completed
                            };
                            if let Some((detail, bg_info)) = wakeup_tools.finish_tool(cid, final_st)
                            {
                                let _ = evt_tx
                                    .send(DriverEvent::ToolCall {
                                        call_id: cid.clone(),
                                        status: final_st,
                                        detail,
                                        background_task: bg_info,
                                    })
                                    .await;
                            }
                        }
                        if !canceled {
                            *consecutive_self_heals = 0;
                        }
                    }
                    WakeupStep::Thinking { id, text } => {
                        if active_turn_id.is_none() && autonomous_turn_id.is_none() {
                            *autonomous_waiting_source = None;
                            let tid = format!("wakeup_{}", uuid::Uuid::new_v4().simple());
                            *autonomous_turn_id = Some(tid.clone());
                            *autonomous_wakeup_source = Some("background_task".into());
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                                    turn_id: tid,
                                    source: "background_task".into(),
                                }))
                                .await;
                        }
                        replay_filter.record_wakeup_thinking(&id, &text);
                        let _ = evt_tx
                            .send(DriverEvent::ThinkingText { item_id: id, text })
                            .await;
                    }
                    WakeupStep::Message { id, text } => {
                        if active_turn_id.is_none() && autonomous_turn_id.is_none() {
                            *autonomous_waiting_source = None;
                            let tid = format!("wakeup_{}", uuid::Uuid::new_v4().simple());
                            *autonomous_turn_id = Some(tid.clone());
                            *autonomous_wakeup_source = Some("background_task".into());
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                                    turn_id: tid,
                                    source: "background_task".into(),
                                }))
                                .await;
                        }
                        replay_filter.record_wakeup_message(&text);
                        let _ = evt_tx
                            .send(DriverEvent::AssistantText {
                                item_id: id,
                                text,
                                streaming: false,
                            })
                            .await;
                    }
                    WakeupStep::Tool {
                        call_id,
                        status,
                        detail,
                    } => {
                        wakeup_tools.mark_wakeup_generation();
                        replay_filter.mark_wakeup_activity();
                        if let WakeupToolResolution::Emit {
                            call_id: canon_id,
                            status: emit_status,
                            detail: emit_detail,
                            background_task,
                        } = wakeup_tools.resolve_wakeup_tool(&call_id, status, detail)
                        {
                            if let ToolCallDetail::Subagent {
                                child_agent_id: Some(ref child_conv_id),
                                ref role,
                                ref prompt_preview,
                            } = emit_detail
                            {
                                if emit_status == ToolCallStatus::Failed {
                                    fail_agy_subagent_monitor(
                                        child_conv_id,
                                        subagent_monitors,
                                        evt_tx,
                                    )
                                    .await;
                                } else {
                                    register_agy_subagent_monitor_in_dir(
                                        agent_id,
                                        child_conv_id,
                                        role,
                                        prompt_preview,
                                        false,
                                        false,
                                        Some(agy_data_dir),
                                        subagent_monitors,
                                        evt_tx,
                                    )
                                    .await;
                                }
                            } else if let Some(recipient_id) =
                                extract_send_message_recipient_from_detail(&emit_detail)
                            {
                                resume_agy_subagent_monitor(
                                    &recipient_id,
                                    subagent_monitors,
                                    evt_tx,
                                )
                                .await;
                            }
                            if matches!(
                                emit_status,
                                ToolCallStatus::Completed | ToolCallStatus::Failed
                            ) {
                                tool_cache.complete(&canon_id);
                            } else {
                                tool_cache.insert(canon_id.clone(), emit_detail.clone());
                            }
                            let _ = evt_tx
                                .send(DriverEvent::ToolCall {
                                    call_id: canon_id,
                                    status: emit_status,
                                    detail: emit_detail,
                                    background_task,
                                })
                                .await;
                        }
                    }
                    WakeupStep::SubagentSpawned {
                        subagent_id,
                        role,
                        prompt_preview,
                    } => {
                        register_agy_subagent_monitor_in_dir(
                            agent_id,
                            &subagent_id,
                            &role,
                            &prompt_preview,
                            false,
                            false,
                            Some(agy_data_dir),
                            subagent_monitors,
                            evt_tx,
                        )
                        .await;
                    }
                    WakeupStep::SubagentMessaged { subagent_id } => {
                        resume_agy_subagent_monitor(&subagent_id, subagent_monitors, evt_tx).await;
                    }
                    WakeupStep::SubagentsCanceled { ids } => {
                        cancel_agy_subagent_monitors(ids.as_deref(), subagent_monitors, evt_tx)
                            .await;
                    }
                    WakeupStep::UserMessage { .. } => {}
                    WakeupStep::Notice { level, message, .. } => {
                        if level != "info" {
                            warn!(
                                agent_id = %agent_id,
                                session_id = %session_id,
                                level = %level,
                                notice = %message,
                                "Antigravity post-turn wakeup reported runtime notice"
                            );
                        }
                        let _ = evt_tx.send(DriverEvent::Notice { level, message }).await;
                    }
                    WakeupStep::Failed { message } => {
                        warn!(
                            agent_id = %agent_id,
                            session_id = %session_id,
                            error = %message,
                            "Antigravity post-turn wakeup failed after retries"
                        );
                        *autonomous_turn_id = None;
                        *autonomous_wakeup_source = None;
                        *autonomous_waiting_source = None;
                        pending_perms.clear();
                        pending_plan_mode_switches.clear();
                        pending_elicits.clear();
                        pending_gate_order.clear();
                        *last_ask_question_raw = None;
                        for (cid, detail, bg_info) in
                            wakeup_tools.settle_open_tools(&bg_tracker.active_call_ids())
                        {
                            tool_cache.complete(&cid);
                            let _ = evt_tx
                                .send(DriverEvent::ToolCall {
                                    call_id: cid,
                                    status: ToolCallStatus::Failed,
                                    detail,
                                    background_task: bg_info,
                                })
                                .await;
                        }
                        transcript_monitor.emit_pending_usage(evt_tx).await;
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                message,
                                recoverable: true,
                            }))
                            .await;
                    }
                    WakeupStep::Settled => {
                        *autonomous_wakeup_source = None;
                        pending_perms.clear();
                        pending_plan_mode_switches.clear();
                        pending_elicits.clear();
                        pending_gate_order.clear();
                        *last_ask_question_raw = None;
                        // Close any open wakeup/ACP tools not tied to still-running background tasks
                        let active_bg_calls = bg_tracker.active_call_ids();
                        for (cid, detail, bg_info) in
                            wakeup_tools.settle_open_tools(&active_bg_calls)
                        {
                            tool_cache.complete(&cid);
                            let _ = evt_tx
                                .send(DriverEvent::ToolCall {
                                    call_id: cid,
                                    status: ToolCallStatus::Completed,
                                    detail,
                                    background_task: bg_info,
                                })
                                .await;
                        }
                        transcript_monitor.emit_pending_usage(evt_tx).await;
                        if uncertain_prompts.as_deref().is_none_or(|u| u.is_empty())
                            && let Some(next_q) = crate::driver::pop_next_queued_prompt(
                                pending_interrupt_replacement,
                                pending_human_steers,
                                pending_prompts,
                            )
                        {
                            *autonomous_turn_id = None;
                            *autonomous_waiting_source = None;
                            dispatch_queued_agy_prompt(
                                next_q,
                                true,
                                true,
                                shim,
                                session_id,
                                attachments_dir,
                                prompt_media_caps,
                                next_rpc_id,
                                rpc_registry,
                                active_turn_id,
                                active_prompt_rpc_key,
                                autonomous_turn_id,
                                autonomous_waiting_source,
                                transcript_monitor,
                                replay_filter,
                                seg_state,
                                last_ask_question_raw,
                                wakeup_tools,
                                busy_retry_counts,
                                inject_handoff_on_next_prompt,
                                pending_handoff_context,
                                pending_interrupted_reply_handoff,
                                active_turn_message_ids,
                                last_dispatched_prompt,
                                pending_interrupt_replacement,
                                pending_human_steers,
                                pending_prompts,
                                uncertain_prompts,
                                evt_tx,
                            )
                            .await?;
                            break;
                        } else if !user_interrupted && bg_tracker.has_blocking_tasks() {
                            // Still waiting for background task(s): remain active, do NOT drop to Idle!
                            let label = bg_tracker.waiting_source_label();
                            let keep_existing = autonomous_turn_id
                                .as_deref()
                                .is_some_and(|tid| tid.starts_with("bgwait_"))
                                && autonomous_waiting_source.as_deref() == Some(label.as_str());
                            if !keep_existing {
                                let wait_tid = format!("bgwait_{}", uuid::Uuid::new_v4().simple());
                                *autonomous_turn_id = Some(wait_tid.clone());
                                *autonomous_waiting_source = Some(label.clone());
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(
                                        AgentStatus::AutonomousWakeup {
                                            turn_id: wait_tid,
                                            source: label,
                                        },
                                    ))
                                    .await;
                            }
                        } else if pending_self_heal.is_none() && autonomous_turn_id.take().is_some()
                        {
                            *autonomous_waiting_source = None;
                            let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                .await;
                        }
                    }
                }
            }

            // Reap one-shot timers that are past their deadline + grace period without
            // firing (e.g. silently cancelled by Antigravity) so they can never wedge the
            // waiting UI permanently.
            if reap_and_settle_expired_timers(bg_tracker, wakeup_tools, evt_tx).await
                && !transcript_monitor.in_wakeup
            {
                if !bg_tracker.has_blocking_tasks()
                    && pending_self_heal.is_none()
                    && autonomous_turn_id.take().is_some()
                {
                    *autonomous_waiting_source = None;
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                        .await;
                } else if bg_tracker.has_blocking_tasks()
                    && let Some(ref wait_tid) = *autonomous_turn_id
                {
                    let label = bg_tracker.waiting_source_label();
                    if autonomous_waiting_source.as_deref() != Some(label.as_str()) {
                        *autonomous_waiting_source = Some(label.clone());
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                                turn_id: wait_tid.clone(),
                                source: label,
                            }))
                            .await;
                    }
                }
            }

            // Scan `.system_generated/messages/undelivered/` for `MESSAGE_PRIORITY_LOW`
            // background task cancellations (when user did NOT click Stop).
            if !user_interrupted {
                for cancel_ev in transcript_monitor
                    .poll_undelivered_cancellations_async(bg_tracker)
                    .await
                {
                    let tracked_info = bg_tracker.remove(&cancel_ev.task_id);
                    let log_path = cancel_ev
                        .log_path
                        .or_else(|| tracked_info.as_ref().and_then(|i| i.log_path.clone()));
                    let output_tail = match log_path.as_deref() {
                        Some(p) => read_log_tail_async(PathBuf::from(p), 1500).await,
                        None => None,
                    };
                    if let Some(ref info) = tracked_info
                        && let Some(ref cid) = info.call_id
                        && let Some((detail, bg_info)) =
                            wakeup_tools.finish_tool(cid, ToolCallStatus::Failed)
                    {
                        tool_cache.complete(cid);
                        let _ = evt_tx
                            .send(DriverEvent::ToolCall {
                                call_id: cid.clone(),
                                status: ToolCallStatus::Failed,
                                detail,
                                background_task: bg_info,
                            })
                            .await;
                    }
                    if pending_self_heal.is_none() {
                        *pending_self_heal = Some(PendingSelfHeal {
                            task_id: cancel_ev.task_id,
                            reason: cancel_ev.reason,
                            log_path,
                            output_tail,
                            detected_at: Instant::now(),
                            transcript_step_at_detect: transcript_monitor.max_seen_step(),
                        });
                    }
                }
            }

            // Evaluate staged Self-Healing Wakeup after grace period (4s)
            let cancel_self_heal = pending_self_heal.as_ref().is_some_and(|heal| {
                user_interrupted
                    || transcript_monitor.max_seen_step() > heal.transcript_step_at_detect
            });
            if cancel_self_heal {
                // User stopped or `agy` woke up on its own — cancel self-heal
                *pending_self_heal = None;
            } else if pending_self_heal
                .as_ref()
                .is_some_and(|heal| heal.detected_at.elapsed() >= SELF_HEAL_GRACE_PERIOD)
                && let Some(heal) = pending_self_heal.take()
            {
                if *consecutive_self_heals >= MAX_CONSECUTIVE_SELF_HEALS {
                    warn!(
                        agent_id = %agent_id,
                        task_id = %heal.task_id,
                        attempts = *consecutive_self_heals,
                        "Self-healing wakeup loop guard triggered; handing back to user"
                    );
                    let _ = evt_tx
                        .send(DriverEvent::Notice {
                            level: "warning".into(),
                            message: format!(
                                "Background task {} was terminated by a signal ({MAX_CONSECUTIVE_SELF_HEALS} consecutive auto-resume attempts reached). Stopping automatic resume so you can inspect the failure.",
                                heal.task_id
                            ),
                        })
                        .await;
                    if !bg_tracker.has_blocking_tasks() && autonomous_turn_id.take().is_some() {
                        *autonomous_waiting_source = None;
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                            .await;
                    }
                } else {
                    *consecutive_self_heals = consecutive_self_heals.saturating_add(1);
                    let attempt = *consecutive_self_heals;
                    info!(
                        agent_id = %agent_id,
                        task_id = %heal.task_id,
                        attempt,
                        "Dispatching Orbit self-healing wakeup after unexpected signal termination"
                    );
                    let _ = evt_tx
                        .send(DriverEvent::Notice {
                            level: "info".into(),
                            message: format!(
                                "Background task {} ended unexpectedly due to an OS signal (not user-canceled); automatically resuming agent (attempt {attempt}/{MAX_CONSECUTIVE_SELF_HEALS})…",
                                heal.task_id
                            ),
                        })
                        .await;
                    let recovery_turn = format!("selfheal_{}", uuid::Uuid::new_v4().simple());
                    let recovery_prompt = build_self_heal_prompt(&heal, attempt);
                    active_turn_message_ids.clear();
                    wakeup_tools.begin_turn();
                    dispatch_agy_prompt(
                        shim,
                        session_id,
                        attachments_dir,
                        prompt_media_caps,
                        next_rpc_id,
                        rpc_registry,
                        active_turn_id,
                        active_prompt_rpc_key,
                        autonomous_turn_id,
                        autonomous_waiting_source,
                        transcript_monitor,
                        replay_filter,
                        seg_state,
                        last_ask_question_raw,
                        evt_tx,
                        recovery_turn,
                        recovery_prompt,
                        None,
                        None,
                    )
                    .await
                    .map_err(|_| ())?;
                }
            }
        }
    }

    brain_watch.set_targets(collect_agy_watch_targets(
        transcript_monitor,
        subagent_monitors,
    ));
    Ok(())
}
