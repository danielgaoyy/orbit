//! Antigravity maintenance pass, foreground/post-turn background-task reconciliation,
//! wakeup/settle orchestration, undelivered cancellations, and self-healing dispatch.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::time::{Duration, Instant};

use chrono::Utc;
use orbit_protocol::{
    AgentStatus, AgentWaitingSummary, BackgroundTaskInfo, ProviderSubagentStatus, ToolCallDetail,
    ToolCallStatus,
};
use tokio::sync::mpsc;
use tracing::{info, warn};

use super::*;
use crate::driver::{DriverEvent, QueuedDriverPrompt};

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
                schedule_spec,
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
                            schedule_spec.as_ref(),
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
                        schedule_spec,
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
            BgTaskDelta::Compacting { .. } => {
                let _ = evt_tx
                    .send(DriverEvent::Notice {
                        level: "compaction_live".into(),
                        message: "Compacting context…".into(),
                    })
                    .await;
            }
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
            schedule_spec: item.schedule_spec,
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

impl super::actor::AgyActorState {
    pub(super) async fn materialize_due_unbound_bg_tasks_self(
        &mut self,
        force_all: bool,
        reconcile_in_place_only: bool,
    ) {
        materialize_due_unbound_bg_tasks(
            &self.cfg.agent_id,
            force_all,
            reconcile_in_place_only,
            &mut self.wakeup_tools,
            &mut self.bg_tracker,
            &mut self.core.tool_cache,
            &mut self.subagent_monitors,
            &self.evt_tx,
        )
        .await;
    }

    /// Authoritative structured breakdown of all provider-owned asynchronous wait dependencies
    /// currently keeping this Antigravity session passively alive (blocking background commands,
    /// armed timers/crons, and running native `invoke_subagent` monitors).
    pub(super) fn active_waiting_summary(&self) -> AgentWaitingSummary {
        let mut summary = self.bg_tracker.blocking_waiting_summary();
        summary.subagents = self
            .subagent_monitors
            .values()
            .filter(|entry| entry.desc.status == ProviderSubagentStatus::Running)
            .count() as u32;
        summary
    }

    pub(super) async fn wake_from_foreground_bg_wait(
        &mut self,
        emit_running: bool,
        reset_transcript_settle: bool,
    ) {
        if !self.foreground_bg_wait {
            return;
        }
        self.foreground_bg_wait = false;
        self.autonomous_turn_id = None;
        self.last_foreground_wait_summary = None;
        self.autonomous_waiting_summary = None;
        if reset_transcript_settle {
            self.transcript_monitor.reset_foreground_settle_state();
        }
        if emit_running && let Some(ref tid) = self.active_turn_id {
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Running {
                    turn_id: tid.clone(),
                }))
                .await;
        }
    }

    pub(super) fn is_active_wakeup(&self) -> bool {
        self.autonomous_turn_id
            .as_deref()
            .is_some_and(|id| !id.starts_with("bgwait_"))
            || self.transcript_monitor.in_wakeup
    }

    pub(super) async fn emit_post_gate_status(&mut self) {
        while let Some(front) = self.pending_gate_order.front() {
            if self.pending_perms.contains_key(front) || self.pending_elicits.contains_key(front) {
                break;
            }
            self.pending_gate_order.pop_front();
        }
        let next_req_id = self
            .pending_gate_order
            .front()
            .cloned()
            .or_else(|| self.pending_perms.keys().next().cloned())
            .or_else(|| self.pending_elicits.keys().next().cloned());
        if let Some(req_id) = next_req_id {
            let turn_id = self
                .active_turn_id
                .clone()
                .or_else(|| self.autonomous_turn_id.clone())
                .unwrap_or_default();
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission {
                        turn_id,
                        request_id: req_id,
                    },
                ))
                .await;
        } else if let Some(ref tid) = self.active_turn_id {
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Running {
                    turn_id: tid.clone(),
                }))
                .await;
        } else if let Some(ref wake_tid) = self.autonomous_turn_id {
            if wake_tid.starts_with("bgwait_") {
                let waiting_on = self.active_waiting_summary();
                if waiting_on.is_empty() {
                    self.autonomous_turn_id = None;
                    self.autonomous_waiting_summary = None;
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                        .await;
                } else {
                    self.autonomous_waiting_summary = Some(waiting_on);
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Waiting {
                            turn_id: Some(wake_tid.clone()),
                            waiting_on,
                        }))
                        .await;
                }
            } else {
                let source = self
                    .autonomous_wakeup_source
                    .as_deref()
                    .unwrap_or("background_task")
                    .to_string();
                let _ = self
                    .evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                        turn_id: wake_tid.clone(),
                        source,
                    }))
                    .await;
            }
        }
    }

    pub(super) async fn cancel_pending_perms_and_elicits(&mut self) {
        self.pending_gate_order.clear();
        for (_, p) in self.pending_perms.drain() {
            let resp = serde_json::json!({
                "jsonrpc": "2.0",
                "id": p.rpc_id,
                "result": { "outcome": { "outcome": "cancelled" } }
            })
            .to_string();
            let _ = self.shim.write_stdin_line(resp).await;
        }
        for (_, el) in self.pending_elicits.drain() {
            let resp = serde_json::json!({
                "jsonrpc": "2.0",
                "id": el.rpc_id,
                "result": { "action": "cancel" }
            })
            .to_string();
            let _ = self.shim.write_stdin_line(resp).await;
        }
        self.last_ask_question_raw = None;
    }

    pub(super) fn compute_next_wake_deadline(&self) -> Option<tokio::time::Instant> {
        let now = Instant::now();
        let mut earliest: Option<Instant> = None;
        let mut push_deadline = |d: Instant| {
            earliest = Some(match earliest {
                Some(prev) => prev.min(d),
                None => d,
            });
        };
        if let Some(d) = self.transcript_monitor.next_deadline(now) {
            push_deadline(d);
        }
        let waiting_summary = self.active_waiting_summary();
        if self.active_turn_id.is_some() && !self.foreground_bg_wait && !waiting_summary.is_empty()
        {
            let has_open_non_bg = self
                .wakeup_tools
                .has_open_non_bg_tools(&self.bg_tracker.active_call_ids());
            if let Some(d) = self
                .transcript_monitor
                .next_foreground_bg_wait_deadline(self.last_acp_update_at, has_open_non_bg)
            {
                push_deadline(d);
            }
        }
        for entry in self.subagent_monitors.values() {
            if let Some(d) = entry.monitor.next_deadline(now) {
                push_deadline(d);
            }
        }
        if let Some(d) = self.bg_tracker.next_timer_expiry_instant(Utc::now(), now) {
            push_deadline(d);
        }
        if let Some(d) = self.bg_tracker.next_unbound_synth_instant() {
            push_deadline(d);
        }
        if let Some(ref heal) = self.pending_self_heal {
            push_deadline(heal.detected_at + SELF_HEAL_GRACE_PERIOD);
        }

        let has_running_subagent = self
            .subagent_monitors
            .values()
            .any(|entry| entry.desc.status == ProviderSubagentStatus::Running);
        let is_active = self.active_turn_id.is_some()
            || self.autonomous_turn_id.is_some()
            || self.bg_tracker.has_blocking_tasks()
            || self.pending_self_heal.is_some()
            || self.transcript_monitor.in_wakeup
            || has_running_subagent;

        let safety_interval = if !self.brain_watch.is_healthy() {
            if is_active || self.transcript_monitor.wakeup_idle_settled {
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
            push_deadline((self.last_maintenance_poll + iv).max(now + Duration::from_millis(20)));
        }

        earliest.map(|d| tokio::time::Instant::now() + d.saturating_duration_since(now))
    }

    async fn ensure_autonomous_wakeup_status(&mut self) {
        if self.active_turn_id.is_none() && self.autonomous_turn_id.is_none() {
            self.autonomous_waiting_summary = None;
            let tid = format!("wakeup_{}", uuid::Uuid::new_v4().simple());
            self.autonomous_turn_id = Some(tid.clone());
            self.autonomous_wakeup_source = Some("background_task".into());
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                    turn_id: tid,
                    source: "background_task".into(),
                }))
                .await;
        }
    }

    async fn settle_open_wakeup_tools(&mut self, final_st: ToolCallStatus) {
        let active_bg_calls = self.bg_tracker.active_call_ids();
        for (cid, detail, bg_info) in self.wakeup_tools.settle_open_tools(&active_bg_calls) {
            self.core.tool_cache.complete(&cid);
            let _ = self
                .evt_tx
                .send(DriverEvent::ToolCall {
                    call_id: cid,
                    status: final_st,
                    detail,
                    background_task: bg_info,
                })
                .await;
        }
    }

    async fn apply_common_wakeup_step(
        &mut self,
        wake_ev: WakeupStep,
        ensure_autonomous_on_output: bool,
    ) {
        match wake_ev {
            WakeupStep::BackgroundTaskStarted {
                task_id,
                call_id,
                description,
                log_path,
                expires_at,
                command,
            } => {
                self.wakeup_tools.mark_wakeup_generation();
                self.replay_filter.mark_wakeup_activity();
                let bg_info = BackgroundTaskInfo {
                    task_id: Some(task_id.clone()),
                    label: description.clone(),
                    log_path: log_path.clone(),
                };
                let canon_cid = call_id
                    .map(|cid| self.wakeup_tools.canonical_id_for_wakeup(&cid).to_string())
                    .or_else(|| self.bg_tracker.call_id_for(&task_id).map(ToOwned::to_owned))
                    .or_else(|| {
                        self.wakeup_tools.find_matching_call_id_for_bg_task(
                            description.as_deref(),
                            command.as_deref(),
                            None,
                        )
                    });
                if let Some(ref cid) = canon_cid {
                    self.wakeup_tools.mark_background_task(cid, bg_info.clone());
                }
                self.bg_tracker.record_started_with_expiry(
                    task_id,
                    canon_cid,
                    log_path,
                    Some(bg_info),
                    expires_at,
                );
            }
            WakeupStep::BackgroundTaskCompleted { task_id, canceled } => {
                if let Some(info) = self.bg_tracker.remove(&task_id)
                    && let Some(ref cid) = info.call_id
                {
                    self.core.tool_cache.complete(cid);
                    let final_st = if canceled {
                        ToolCallStatus::Failed
                    } else {
                        ToolCallStatus::Completed
                    };
                    if let Some((detail, bg_info)) = self.wakeup_tools.finish_tool(cid, final_st) {
                        let _ = self
                            .evt_tx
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
                    self.consecutive_self_heals = 0;
                }
            }
            WakeupStep::Thinking { id, text } => {
                if ensure_autonomous_on_output {
                    self.ensure_autonomous_wakeup_status().await;
                }
                self.replay_filter.record_wakeup_thinking(&id, &text);
                let _ = self
                    .evt_tx
                    .send(DriverEvent::ThinkingText { item_id: id, text })
                    .await;
            }
            WakeupStep::Message { id, text } => {
                if ensure_autonomous_on_output {
                    self.ensure_autonomous_wakeup_status().await;
                }
                self.replay_filter.record_wakeup_message(&text);
                let _ = self
                    .evt_tx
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
                self.wakeup_tools.mark_wakeup_generation();
                self.replay_filter.mark_wakeup_activity();
                if let WakeupToolResolution::Emit {
                    call_id: canon_id,
                    status: emit_status,
                    detail: emit_detail,
                    background_task,
                } = self
                    .wakeup_tools
                    .resolve_wakeup_tool(&call_id, status, detail)
                {
                    if let ToolCallDetail::Subagent {
                        child_agent_id: Some(ref child_conv_id),
                        ref role,
                        ref prompt_preview,
                        ..
                    } = emit_detail
                    {
                        if emit_status == ToolCallStatus::Failed {
                            fail_agy_subagent_monitor(
                                child_conv_id,
                                &mut self.subagent_monitors,
                                &self.evt_tx,
                            )
                            .await;
                        } else {
                            register_agy_subagent_monitor_in_dir(
                                &self.cfg.agent_id,
                                child_conv_id,
                                role,
                                prompt_preview,
                                false,
                                false,
                                Some(self.agy_data_dir.as_path()),
                                &mut self.subagent_monitors,
                                &self.evt_tx,
                            )
                            .await;
                        }
                    } else if let Some(recipient_id) =
                        extract_send_message_recipient_from_detail(&emit_detail)
                    {
                        resume_agy_subagent_monitor(
                            &recipient_id,
                            &mut self.subagent_monitors,
                            &self.evt_tx,
                        )
                        .await;
                    }
                    if matches!(
                        emit_status,
                        ToolCallStatus::Completed | ToolCallStatus::Failed
                    ) {
                        self.core.tool_cache.complete(&canon_id);
                    } else {
                        self.core
                            .tool_cache
                            .insert(canon_id.clone(), emit_detail.clone());
                    }
                    let _ = self
                        .evt_tx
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
                    &self.cfg.agent_id,
                    &subagent_id,
                    &role,
                    &prompt_preview,
                    false,
                    false,
                    Some(self.agy_data_dir.as_path()),
                    &mut self.subagent_monitors,
                    &self.evt_tx,
                )
                .await;
            }
            WakeupStep::SubagentMessaged { subagent_id } => {
                resume_agy_subagent_monitor(
                    &subagent_id,
                    &mut self.subagent_monitors,
                    &self.evt_tx,
                )
                .await;
            }
            WakeupStep::SubagentsCanceled { ids } => {
                cancel_agy_subagent_monitors(
                    ids.as_deref(),
                    &mut self.subagent_monitors,
                    &self.evt_tx,
                )
                .await;
            }
            WakeupStep::Notice { level, message, .. } => {
                if level != "info" {
                    warn!(
                        agent_id = %self.cfg.agent_id,
                        session_id = %self.session_id,
                        level = %level,
                        notice = %message,
                        "Antigravity post-turn wakeup reported runtime notice"
                    );
                }
                let _ = self
                    .evt_tx
                    .send(DriverEvent::Notice { level, message })
                    .await;
            }
            WakeupStep::Started { .. }
            | WakeupStep::UserMessage { .. }
            | WakeupStep::Settled
            | WakeupStep::Failed { .. } => {}
        }
    }

    pub(super) async fn flush_wakeup_steps_before_steer(&mut self) {
        for wake_ev in self.transcript_monitor.poll_post_turn_wakeup_async().await {
            match wake_ev {
                WakeupStep::Settled => {
                    self.settle_open_wakeup_tools(ToolCallStatus::Completed)
                        .await
                }
                WakeupStep::Failed { .. } => {
                    self.settle_open_wakeup_tools(ToolCallStatus::Failed).await
                }
                other => self.apply_common_wakeup_step(other, false).await,
            }
        }
        self.transcript_monitor
            .emit_pending_usage(&self.evt_tx)
            .await;
        self.transcript_monitor.in_wakeup = self.transcript_monitor.always_active;
        self.autonomous_turn_id = None;
        self.autonomous_wakeup_source = None;
    }

    async fn dispatch_concurrent_prompt_from_bg_wait(
        &mut self,
        next_q: QueuedDriverPrompt,
        record_uncertain_on_timeout: bool,
    ) -> Result<(), ()> {
        flush_replay_buffers_to_stream(&mut self.replay_filter, &mut self.seg_state, &self.evt_tx)
            .await;
        self.replay_filter.clear_all();
        self.wakeup_tools.clear_replay_generation();
        self.clear_foreground_wait_state(true);
        finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
        self.supersede_active_prompt_for_concurrent_dispatch().await;
        let (dispatch_shim_key, emit_activated_msg) =
            derive_queued_drain_shim_key(&next_q, &self.busy_retry_counts);
        self.dispatch_prompt_with_opts(
            next_q,
            dispatch_shim_key,
            emit_activated_msg,
            None,
            None,
            super::actor::AgyPromptDispatchOpts {
                apply_session_handoff: true,
                apply_interrupted_handoff: true,
                begin_wakeup_tools: false,
                record_concurrent_key: true,
                record_seen_prompt_id: false,
                drop_superseded_on_closed: true,
                emit_exited_on_fatal: true,
                fatal_on_any_err: false,
                drop_queued_on_closed: true,
                record_uncertain_on_timeout,
            },
        )
        .await
    }

    pub(super) async fn run_maintenance_pass(
        &mut self,
        allow_queued_drain: bool,
    ) -> Result<(), ()> {
        for (sub_id, entry) in self.subagent_monitors.iter_mut() {
            if entry.desc.status != ProviderSubagentStatus::Running
                && !entry.monitor.has_unconsumed_growth()
            {
                continue;
            }
            poll_agy_subagent_monitor(sub_id, entry, &self.evt_tx).await;
        }
        prune_terminal_subagent_monitors_default(&mut self.subagent_monitors);

        if !self.cancelling_active_turn {
            if self.active_turn_id.is_some() {
                let bg_deltas = self
                    .transcript_monitor
                    .poll_foreground_bg_deltas_async()
                    .await;
                self.transcript_monitor
                    .emit_live_context_telemetry(self.current_base_model.as_deref(), &self.evt_tx)
                    .await;
                let had_wakeup_activity = bg_deltas
                    .iter()
                    .any(|d| matches!(d, BgTaskDelta::WakeupActivity));
                let just_compacted = bg_deltas
                    .iter()
                    .any(|d| matches!(d, BgTaskDelta::Compacted { .. }));
                for delta in &bg_deltas {
                    if let BgTaskDelta::Compacting { step_idx } = delta {
                        self.live_checkpoint_probe.mark_emitted(*step_idx);
                    }
                }
                if !bg_deltas.is_empty() {
                    apply_foreground_bg_deltas_with_mode(
                        &self.cfg.agent_id,
                        bg_deltas,
                        false,
                        false,
                        true,
                        &mut self.wakeup_tools,
                        &mut self.bg_tracker,
                        &mut self.core.tool_cache,
                        &mut self.subagent_monitors,
                        &self.evt_tx,
                    )
                    .await;
                }
                if !just_compacted
                    && let Some(cp_step) = self
                        .live_checkpoint_probe
                        .poll_new_in_progress_checkpoint_async(
                            self.transcript_monitor.max_seen_step(),
                        )
                        .await
                    && self
                        .transcript_monitor
                        .mark_live_checkpoint_notified(cp_step)
                {
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::Notice {
                            level: "compaction_live".into(),
                            message: "Compacting context…".into(),
                        })
                        .await;
                }
                self.materialize_due_unbound_bg_tasks_self(false, false)
                    .await;
                let _ = reap_and_settle_expired_timers(
                    &mut self.bg_tracker,
                    &mut self.wakeup_tools,
                    &self.evt_tx,
                )
                .await;
                let waiting_summary = self.active_waiting_summary();
                if self.foreground_bg_wait {
                    if had_wakeup_activity {
                        self.wake_from_foreground_bg_wait(true, false).await;
                    } else if allow_queued_drain
                        && self.pending_perms.is_empty()
                        && self.pending_elicits.is_empty()
                        && self.core.pending_interrupt_replacement.is_none()
                        && self.core.uncertain_prompts.is_empty()
                        && let Some(next_q) = self
                            .core
                            .pending_human_steers
                            .pop_front()
                            .or_else(|| self.core.pending_prompts.pop_front())
                    {
                        self.dispatch_concurrent_prompt_from_bg_wait(next_q, true)
                            .await?;
                    } else if waiting_summary.is_empty() {
                        // All tracked timers/bg tasks/subagents settled without a wakeup step:
                        // converge cleanly to `Idle` while keeping `foreground_bg_wait = true` so
                        // any late ACP activity still wakes to `Running` and user/peer prompts
                        // dispatch immediately without queueing.
                        if self.last_foreground_wait_summary.take().is_some()
                            || self.autonomous_turn_id.take().is_some()
                        {
                            self.autonomous_waiting_summary = None;
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                .await;
                        }
                    } else if self.last_foreground_wait_summary != Some(waiting_summary) {
                        let wait_tid = self
                            .autonomous_turn_id
                            .clone()
                            .filter(|t| t.starts_with("bgwait_"))
                            .unwrap_or_else(|| format!("bgwait_{}", uuid::Uuid::new_v4().simple()));
                        self.autonomous_turn_id = Some(wait_tid.clone());
                        self.last_foreground_wait_summary = Some(waiting_summary);
                        self.autonomous_waiting_summary = Some(waiting_summary);
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Waiting {
                                turn_id: Some(wait_tid),
                                waiting_on: waiting_summary,
                            }))
                            .await;
                    }
                } else if !waiting_summary.is_empty()
                    && self.pending_perms.is_empty()
                    && self.pending_elicits.is_empty()
                    && self.core.pending_interrupt_replacement.is_none()
                {
                    let now = Instant::now();
                    let active_bg_calls = self.bg_tracker.active_call_ids();
                    let has_open_non_bg = self.wakeup_tools.has_open_non_bg_tools(&active_bg_calls);
                    let stale_open_tools_ready = has_open_non_bg
                        && self
                            .transcript_monitor
                            .foreground_bg_wait_stale_open_tools_ready(
                                now,
                                self.last_acp_update_at,
                            );
                    if stale_open_tools_ready {
                        let settlements: Vec<(String, ToolCallStatus)> = self
                            .wakeup_tools
                            .settle_open_tools(&active_bg_calls)
                            .into_iter()
                            .map(|(cid, _, _)| {
                                self.core.tool_cache.complete(&cid);
                                (cid, ToolCallStatus::Completed)
                            })
                            .collect();
                        if !settlements.is_empty() {
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::ReconcileBackgroundTasks(settlements))
                                .await;
                        }
                    }
                    let ready = stale_open_tools_ready
                        || self.transcript_monitor.foreground_bg_wait_ready(
                            now,
                            self.last_acp_update_at,
                            has_open_non_bg,
                        );
                    if ready {
                        finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
                        self.seg_state.latest_msg_text = None;
                        self.transcript_monitor
                            .emit_pending_usage(&self.evt_tx)
                            .await;
                        let tid_opt = self.active_turn_id.clone();
                        self.core
                            .emit_settled_active_turn(tid_opt.as_deref(), &self.evt_tx)
                            .await;
                        if allow_queued_drain
                            && self.core.uncertain_prompts.is_empty()
                            && let Some(next_q) = self
                                .core
                                .pending_human_steers
                                .pop_front()
                                .or_else(|| self.core.pending_prompts.pop_front())
                        {
                            self.dispatch_concurrent_prompt_from_bg_wait(next_q, true)
                                .await?;
                        } else {
                            self.foreground_bg_wait = true;
                            let wait_tid = format!("bgwait_{}", uuid::Uuid::new_v4().simple());
                            self.autonomous_turn_id = Some(wait_tid.clone());
                            self.last_foreground_wait_summary = Some(waiting_summary);
                            self.autonomous_waiting_summary = Some(waiting_summary);
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Waiting {
                                    turn_id: Some(wait_tid),
                                    waiting_on: waiting_summary,
                                }))
                                .await;
                        }
                    }
                }
            } else {
                let wake_steps = self.transcript_monitor.poll_post_turn_wakeup_async().await;
                self.transcript_monitor
                    .emit_live_context_telemetry(self.current_base_model.as_deref(), &self.evt_tx)
                    .await;
                let mut wake_compacted = false;
                for wake_ev in wake_steps {
                    match wake_ev {
                        WakeupStep::Started { source } => {
                            self.pending_self_heal = None;
                            self.autonomous_waiting_summary = None;
                            self.wakeup_tools.begin_turn();
                            self.wakeup_tools.mark_wakeup_generation();
                            let tid = format!("wakeup_{}", uuid::Uuid::new_v4().simple());
                            self.autonomous_turn_id = Some(tid.clone());
                            self.autonomous_wakeup_source = Some(source.clone());
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                                    turn_id: tid,
                                    source,
                                }))
                                .await;
                        }
                        WakeupStep::Failed { message } => {
                            warn!(
                                agent_id = %self.cfg.agent_id,
                                session_id = %self.session_id,
                                error = %message,
                                "Antigravity post-turn wakeup failed after retries"
                            );
                            self.autonomous_turn_id = None;
                            self.autonomous_wakeup_source = None;
                            self.autonomous_waiting_summary = None;
                            self.pending_perms.clear();
                            self.pending_plan_mode_switches.clear();
                            self.pending_elicits.clear();
                            self.pending_gate_order.clear();
                            self.last_ask_question_raw = None;
                            self.settle_open_wakeup_tools(ToolCallStatus::Failed).await;
                            self.transcript_monitor
                                .emit_pending_usage(&self.evt_tx)
                                .await;
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                    message,
                                    recoverable: true,
                                }))
                                .await;
                        }
                        WakeupStep::Settled => {
                            self.autonomous_wakeup_source = None;
                            self.pending_perms.clear();
                            self.pending_plan_mode_switches.clear();
                            self.pending_elicits.clear();
                            self.pending_gate_order.clear();
                            self.last_ask_question_raw = None;
                            self.settle_open_wakeup_tools(ToolCallStatus::Completed)
                                .await;
                            self.transcript_monitor
                                .emit_pending_usage(&self.evt_tx)
                                .await;
                            let waiting_summary = self.active_waiting_summary();
                            if allow_queued_drain
                                && self.core.uncertain_prompts.is_empty()
                                && let Some(next_q) = self.core.pop_next_queued_prompt()
                            {
                                self.autonomous_turn_id = None;
                                self.autonomous_waiting_summary = None;
                                self.dispatch_queued_prompt(next_q, true, true, true)
                                    .await?;
                                break;
                            } else if !self.user_interrupted && !waiting_summary.is_empty() {
                                let keep_existing = self
                                    .autonomous_turn_id
                                    .as_deref()
                                    .is_some_and(|tid| tid.starts_with("bgwait_"))
                                    && self.autonomous_waiting_summary == Some(waiting_summary);
                                if !keep_existing {
                                    let wait_tid =
                                        format!("bgwait_{}", uuid::Uuid::new_v4().simple());
                                    self.autonomous_turn_id = Some(wait_tid.clone());
                                    self.autonomous_waiting_summary = Some(waiting_summary);
                                    let _ = self
                                        .evt_tx
                                        .send(DriverEvent::StatusChanged(AgentStatus::Waiting {
                                            turn_id: Some(wait_tid),
                                            waiting_on: waiting_summary,
                                        }))
                                        .await;
                                }
                            } else if self.pending_self_heal.is_none()
                                && self.autonomous_turn_id.take().is_some()
                            {
                                self.autonomous_waiting_summary = None;
                                let _ = self
                                    .evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                    .await;
                            }
                        }
                        other => {
                            if let WakeupStep::Notice { level: ref lvl, .. } = other
                                && lvl == "compaction"
                            {
                                wake_compacted = true;
                            }
                            self.apply_common_wakeup_step(other, true).await;
                        }
                    }
                }
                if !wake_compacted
                    && (self.autonomous_turn_id.is_some() || self.transcript_monitor.in_wakeup)
                    && let Some(cp_step) = self
                        .live_checkpoint_probe
                        .poll_new_in_progress_checkpoint_async(
                            self.transcript_monitor.max_seen_step(),
                        )
                        .await
                    && self
                        .transcript_monitor
                        .mark_live_checkpoint_notified(cp_step)
                {
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::Notice {
                            level: "compaction_live".into(),
                            message: "Compacting context…".into(),
                        })
                        .await;
                }

                let reaped_timers = reap_and_settle_expired_timers(
                    &mut self.bg_tracker,
                    &mut self.wakeup_tools,
                    &self.evt_tx,
                )
                .await;
                let in_passive_bgwait = self
                    .autonomous_turn_id
                    .as_deref()
                    .is_some_and(|tid| tid.starts_with("bgwait_"));
                if (reaped_timers || in_passive_bgwait) && !self.transcript_monitor.in_wakeup {
                    let waiting_summary = self.active_waiting_summary();
                    if waiting_summary.is_empty()
                        && self.pending_self_heal.is_none()
                        && self.autonomous_turn_id.take().is_some()
                    {
                        self.autonomous_waiting_summary = None;
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                            .await;
                    } else if !waiting_summary.is_empty()
                        && let Some(ref wait_tid) = self.autonomous_turn_id
                        && wait_tid.starts_with("bgwait_")
                        && self.autonomous_waiting_summary != Some(waiting_summary)
                    {
                        self.autonomous_waiting_summary = Some(waiting_summary);
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Waiting {
                                turn_id: Some(wait_tid.clone()),
                                waiting_on: waiting_summary,
                            }))
                            .await;
                    }
                }

                if !self.user_interrupted {
                    for cancel_ev in self
                        .transcript_monitor
                        .poll_undelivered_cancellations_async(&self.bg_tracker)
                        .await
                    {
                        let tracked_info = self.bg_tracker.remove(&cancel_ev.task_id);
                        let log_path = cancel_ev
                            .log_path
                            .or_else(|| tracked_info.as_ref().and_then(|i| i.log_path.clone()));
                        let output_tail = match log_path.as_deref() {
                            Some(p) => {
                                read_log_tail_async(
                                    PathBuf::from(p),
                                    1500,
                                    self.cfg.cwd.clone(),
                                    self.agy_data_dir.clone(),
                                )
                                .await
                            }
                            None => None,
                        };
                        if let Some(ref info) = tracked_info
                            && let Some(ref cid) = info.call_id
                            && let Some((detail, bg_info)) =
                                self.wakeup_tools.finish_tool(cid, ToolCallStatus::Failed)
                        {
                            self.core.tool_cache.complete(cid);
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::ToolCall {
                                    call_id: cid.clone(),
                                    status: ToolCallStatus::Failed,
                                    detail,
                                    background_task: bg_info,
                                })
                                .await;
                        }
                        if self.pending_self_heal.is_none() {
                            self.pending_self_heal = Some(PendingSelfHeal {
                                task_id: cancel_ev.task_id,
                                reason: cancel_ev.reason,
                                log_path,
                                output_tail,
                                detected_at: Instant::now(),
                                transcript_step_at_detect: self.transcript_monitor.max_seen_step(),
                            });
                        }
                    }
                }

                let cancel_self_heal = self.pending_self_heal.as_ref().is_some_and(|heal| {
                    self.user_interrupted
                        || self.transcript_monitor.max_seen_step() > heal.transcript_step_at_detect
                });
                if cancel_self_heal {
                    self.pending_self_heal = None;
                } else if self
                    .pending_self_heal
                    .as_ref()
                    .is_some_and(|heal| heal.detected_at.elapsed() >= SELF_HEAL_GRACE_PERIOD)
                    && let Some(heal) = self.pending_self_heal.take()
                {
                    if self.consecutive_self_heals >= MAX_CONSECUTIVE_SELF_HEALS {
                        warn!(
                            agent_id = %self.cfg.agent_id,
                            task_id = %heal.task_id,
                            attempts = self.consecutive_self_heals,
                            "Self-healing wakeup loop guard triggered; handing back to user"
                        );
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::Notice {
                                level: "warning".into(),
                                message: format!(
                                    "Background task {} was terminated by a signal ({MAX_CONSECUTIVE_SELF_HEALS} consecutive auto-resume attempts reached). Stopping automatic resume so you can inspect the failure.",
                                    heal.task_id
                                ),
                            })
                            .await;
                        if self.active_waiting_summary().is_empty()
                            && self.autonomous_turn_id.take().is_some()
                        {
                            self.autonomous_waiting_summary = None;
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                .await;
                        }
                    } else {
                        self.consecutive_self_heals = self.consecutive_self_heals.saturating_add(1);
                        let attempt = self.consecutive_self_heals;
                        info!(
                            agent_id = %self.cfg.agent_id,
                            task_id = %heal.task_id,
                            attempt,
                            "Dispatching Orbit self-healing wakeup after unexpected signal termination"
                        );
                        let _ = self
                            .evt_tx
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
                        self.core.active_turn_message_ids.clear();
                        self.wakeup_tools.begin_turn();
                        self.dispatch_prompt_inner(
                            recovery_turn,
                            recovery_prompt,
                            None,
                            None,
                            None,
                            None,
                            None,
                        )
                        .await
                        .map_err(|_| ())?;
                    }
                }
            }
        }

        self.refresh_brain_watch_targets();
        Ok(())
    }
}
