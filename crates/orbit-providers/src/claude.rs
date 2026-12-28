//! Native Rust driver for Anthropic Claude Code (`claude` bidirectional `stream-json` Control Protocol
//! + `~/.claude/.credentials.json` / macOS Keychain OAuth Usage).

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::Ordering;

use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, BackgroundTaskInfo, ProviderKind,
    ProviderSubagentDescriptor, SessionMode, ToolCallDetail,
};
use orbit_shim::ShimFrame;
use serde_json::{Value, json};
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::attachments::build_claude_content_blocks_async;
use crate::driver::{
    ActorRuntimeCore, ConfirmUncertainStep, DeferredOpenSegments, DeferredPromptPriority,
    DriverCommand, DriverEvent, EofAttributionStep, FrameAttributionStep, FrameUncertainStep,
    NextShimFrameAction, PendingControlBatch, PromptOrigin, QueuedDriverPrompt,
    ReattachSegmentGuard, SessionLaunchConfig, SessionRpcRegistry, UncertainPreSendResolution,
    UncertainPromptDispatch, UncertainWakeStep, deferred_priority_for, emit_prompt_delivery,
    emit_turn_activated, emit_turn_running_dispatched, handle_query_write_status, wait_deadline,
};

mod account;
mod background_tasks;
mod catalog;
mod control;
mod launch;
mod permissions;
mod result;
mod step_usage;
mod streaming;
mod transfer;
mod usage;

pub(crate) use account::resolve_default_claude_config_dir;
pub use account::{
    ClaudeAccountIdentity, detect_claude_account_identity,
    invalidate_claude_keychain_negative_cache, probe_claude_quota, probe_claude_quota_in_dir,
};
use background_tasks::{claude_waiting_summary, hydrate_reattached_claude_bg_tasks};
pub use catalog::{claude_model_supports_fast_mode, fallback_claude_models, probe_claude_models};
use control::{ClaudeSettingEffect, apply_settled_claude_control_field, claude_mode_flag};
use launch::{ClaudeSessionStartMode, spawn_claude_shim_and_init};
pub use launch::{
    reap_snapshotted_claude_mcp_configs, snapshot_claude_mcp_config_files, spawn_claude_session,
};
#[cfg(all(test, unix))]
use permissions::handle_claude_control_request;
use permissions::handle_claude_control_request_with_extra_roots;
use step_usage::ClaudeStepUsage;
pub use transfer::{ClaudeTransferReport, encode_claude_project_dir_name, transfer_claude_session};
use usage::ClaudeResultUsageTracker;

struct PendingClaudePerm {
    control_request_id: String,
    tool_use_id: String,
    original_input: Value,
    permission_suggestions: Value,
    is_question: bool,
    question_texts: Vec<String>,
    original_plan_markdown: String,
    source_shim_seq: u64,
}

struct PendingClaudePlanModeSwitch {
    request_id: String,
    target_mode: SessionMode,
    previous_mode: SessionMode,
    deferred_perm: Option<(PendingClaudePerm, Value)>,
    delivery_receipt: Option<crate::driver::PermissionDeliveryReceipt>,
}

/// Preserves an actively running foreground turn while cold-reattach replays unconfirmed frames
/// from an earlier settled historical turn (R20-04).
struct SuspendedClaudeLiveTurn {
    turn_id: String,
    message_ids: Vec<String>,
    active_msg_id: String,
    streamed_blocks: HashMap<u64, (String, String)>,
    emitted_text_in_turn: bool,
    last_call_prompt_tokens: Option<u64>,
    root_turn_model: Option<String>,
    turn_step_usage: ClaudeStepUsage,
    reattach_guard: crate::driver::ReattachSegmentGuard,
    deferred_open_segments: crate::driver::DeferredOpenSegments,
}

/// Restores open (`streaming == true`) assistant message accumulators & segment provenance for a
/// Claude turn entered during cold-reattach replay (R21-01 / R22-02), matching ACP & Pi.
#[allow(clippy::too_many_arguments)]
fn hydrate_claude_turn_open_segments(
    active_msg_id: &mut String,
    streamed_blocks: &mut HashMap<u64, (String, String)>,
    emitted_text_in_turn: &mut bool,
    reattach_guard: &mut crate::driver::ReattachSegmentGuard,
    deferred_open_segments: &mut crate::driver::DeferredOpenSegments,
    turn_id: &str,
    boot_seq: u64,
    historical_open_segments: &mut HashMap<String, Vec<crate::driver::PersistedOpenSegment>>,
) {
    streamed_blocks.clear();
    *emitted_text_in_turn = false;
    reattach_guard.clear();
    deferred_open_segments.clear();
    let Some(open_segs) = historical_open_segments.remove(turn_id) else {
        return;
    };
    for seg in open_segs {
        if seg.item_id.is_empty() {
            continue;
        }
        if seg.covered_through_shim_seq > 0 {
            reattach_guard.insert_provenance(
                seg.item_id.clone(),
                crate::driver::OpenSegmentReattachProvenance {
                    covered_through_shim_seq: seg.covered_through_shim_seq,
                    first_source_shim_seq: seg.effective_first_seq(),
                    has_legacy_unsequenced: false,
                    ambiguous_ring_evicted_legacy: false,
                },
            );
        }
        if seg.effective_first_seq() > boot_seq {
            if let Some((base_id, _)) = seg.item_id.rsplit_once('_')
                && !base_id.is_empty()
            {
                *active_msg_id = base_id.to_string();
            }
            deferred_open_segments.insert(seg.item_id, seg.text);
            continue;
        }
        if let Some((base_id, idx_str)) = seg.item_id.rsplit_once('_')
            && let Ok(idx) = idx_str.parse::<u64>()
            && !base_id.is_empty()
        {
            *active_msg_id = base_id.to_string();
            streamed_blocks.insert(idx, ("text".into(), seg.text));
            *emitted_text_in_turn = true;
        }
    }
}

fn sanitize_claude_visible_text(raw: &str) -> std::borrow::Cow<'_, str> {
    if !raw.contains('\r')
        && !raw.contains("[ede_diagnostic]")
        && !raw.contains("[Request interrupted by user")
        && !raw.contains("Interrupted by user")
    {
        return std::borrow::Cow::Borrowed(raw.trim_matches('\n'));
    }
    let mut out = String::with_capacity(raw.len());
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("[ede_diagnostic]")
            || trimmed.starts_with("[Request interrupted by user")
            || trimmed == "Interrupted by user"
            || trimmed == "Interrupted by user."
        {
            continue;
        }
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str(line);
    }
    while out.ends_with('\n') {
        out.pop();
    }
    if out.starts_with('\n') {
        std::borrow::Cow::Owned(out.trim_start_matches('\n').to_string())
    } else {
        std::borrow::Cow::Owned(out)
    }
}

fn build_claude_user_frame(
    session_id: &str,
    content_blocks: Vec<Value>,
    priority_next: bool,
) -> Value {
    let mut obj = serde_json::Map::new();
    obj.insert("type".into(), Value::String("user".into()));
    if !session_id.is_empty() {
        obj.insert("session_id".into(), Value::String(session_id.to_string()));
    }
    obj.insert("parent_tool_use_id".into(), Value::Null);
    obj.insert("uuid".into(), Value::String(Uuid::new_v4().to_string()));
    if priority_next {
        obj.insert("priority".into(), Value::String("next".into()));
    }
    obj.insert(
        "message".into(),
        json!({
            "role": "user",
            "content": content_blocks
        }),
    );
    Value::Object(obj)
}

struct ClaudeActorState {
    cfg: SessionLaunchConfig,
    session_id: String,
    shim: orbit_shim::ShimClient,
    is_reattached: bool,
    forked_natively: bool,
    inject_handoff_on_next_prompt: bool,
    evt_tx: mpsc::Sender<DriverEvent>,
    core: ActorRuntimeCore,
    emitted_session_init: bool,
    emitted_model_known: bool,
    session_model: Option<String>,
    pending_handoff_context: Option<String>,
    pending_fork_first_prompt: Option<QueuedDriverPrompt>,
    next_ctrl_id: i64,
    pending_control_batches: HashMap<String, PendingControlBatch<ClaudeSettingEffect>>,
    pending_plan_mode_switches: HashMap<String, PendingClaudePlanModeSwitch>,
    active_turn_id: Option<String>,
    active_msg_id: String,
    streamed_blocks: HashMap<u64, (String, String)>,
    emitted_text_in_turn: bool,
    reattach_guard: ReattachSegmentGuard,
    deferred_open_segments: DeferredOpenSegments,
    suspended_live_turn: Option<SuspendedClaudeLiveTurn>,
    last_call_prompt_tokens: Option<u64>,
    root_turn_model: Option<String>,
    turn_step_usage: ClaudeStepUsage,
    result_usage_tracker: ClaudeResultUsageTracker,
    managed_dispatches: HashSet<String>,
    pending_perms: HashMap<String, PendingClaudePerm>,
    pending_perm_order: VecDeque<String>,
    autonomous_wakeup_turn_id: Option<String>,
    bg_wait_turn_id: Option<String>,
    user_interrupted: bool,
    steer_interrupt_sent_for_turn: bool,
    declared_tasks: HashMap<String, ProviderSubagentDescriptor>,
    tool_use_to_task: HashMap<String, String>,
    bg_bash_tasks: HashMap<String, (String, ToolCallDetail, BackgroundTaskInfo)>,
    bg_tool_use_to_task: HashMap<String, String>,
    bg_tool_uses: HashMap<String, BackgroundTaskInfo>,
    confirmed_fast_mode: bool,
    active_fast_mode: bool,
    pending_fast_mode_reqs: HashMap<String, bool>,
    current_mode: SessionMode,
    last_plan_file_path: Option<String>,
    last_assistant_text: Option<String>,
}

impl ClaudeActorState {
    async fn next_ctrl_request_id(&mut self) -> String {
        let cid = self
            .core
            .rpc_registry
            .reserve_rpc_id(&mut self.next_ctrl_id)
            .await
            .unwrap_or_else(|_| {
                let id = self.next_ctrl_id;
                self.next_ctrl_id = self.next_ctrl_id.saturating_add(1);
                id
            });
        format!("ctrl_{cid}")
    }

    async fn send_interrupt_control_request(&mut self, cancel_queued: bool) {
        let rid = self.next_ctrl_request_id().await;
        let req = json!({
            "request_id": rid,
            "type": "control_request",
            "request": {
                "subtype": "interrupt",
                "cancel_queued": cancel_queued
            }
        });
        let _ = self.shim.write_stdin_line(req.to_string()).await;
    }

    fn reset_turn_accumulators(&mut self) {
        self.bg_wait_turn_id = None;
        self.steer_interrupt_sent_for_turn = false;
        self.streamed_blocks.clear();
        self.emitted_text_in_turn = false;
        self.last_call_prompt_tokens = None;
        self.root_turn_model = None;
        self.turn_step_usage.reset();
    }

    fn hydrate_turn_open_segments(&mut self, turn_id: &str) {
        hydrate_claude_turn_open_segments(
            &mut self.active_msg_id,
            &mut self.streamed_blocks,
            &mut self.emitted_text_in_turn,
            &mut self.reattach_guard,
            &mut self.deferred_open_segments,
            turn_id,
            self.core.boot_seq,
            &mut self.core.historical_open_segments,
        );
        self.last_call_prompt_tokens = None;
        self.root_turn_model = None;
        self.turn_step_usage.reset();
    }

    fn restore_suspended_turn_fields(
        &mut self,
        suspended: SuspendedClaudeLiveTurn,
        fallback_message_ids: Option<Vec<String>>,
    ) -> String {
        let tid = suspended.turn_id.clone();
        self.active_turn_id = Some(suspended.turn_id);
        self.core.active_turn_message_ids = if !suspended.message_ids.is_empty() {
            suspended.message_ids
        } else {
            fallback_message_ids.unwrap_or_default()
        };
        self.active_msg_id = suspended.active_msg_id;
        self.streamed_blocks = suspended.streamed_blocks;
        self.emitted_text_in_turn = suspended.emitted_text_in_turn;
        self.last_call_prompt_tokens = suspended.last_call_prompt_tokens;
        self.root_turn_model = suspended.root_turn_model;
        self.turn_step_usage = suspended.turn_step_usage;
        self.reattach_guard = suspended.reattach_guard;
        self.deferred_open_segments = suspended.deferred_open_segments;
        tid
    }

    async fn activate_reattach_turn(
        &mut self,
        already: QueuedDriverPrompt,
        historical_recovery: bool,
    ) {
        if historical_recovery {
            if !self.core.active_turn_is_historical_recovery
                && let Some(live_tid) = self.active_turn_id.take()
            {
                self.suspended_live_turn = Some(SuspendedClaudeLiveTurn {
                    turn_id: live_tid,
                    message_ids: std::mem::take(&mut self.core.active_turn_message_ids),
                    active_msg_id: self.active_msg_id.clone(),
                    streamed_blocks: std::mem::take(&mut self.streamed_blocks),
                    emitted_text_in_turn: self.emitted_text_in_turn,
                    last_call_prompt_tokens: self.last_call_prompt_tokens.take(),
                    root_turn_model: self.root_turn_model.take(),
                    turn_step_usage: std::mem::take(&mut self.turn_step_usage),
                    reattach_guard: std::mem::take(&mut self.reattach_guard),
                    deferred_open_segments: std::mem::take(&mut self.deferred_open_segments),
                });
            }
            self.bg_wait_turn_id = None;
            self.steer_interrupt_sent_for_turn = false;
            self.core.active_turn_is_historical_recovery = true;
            self.active_turn_id = Some(already.turn_id.clone());
            self.core.active_turn_message_ids = already.message_ids;
            self.hydrate_turn_open_segments(&already.turn_id);
            emit_turn_activated(&self.evt_tx, &already.turn_id, already.message_id).await;
            return;
        }
        self.bg_wait_turn_id = None;
        self.steer_interrupt_sent_for_turn = false;
        self.core.active_turn_is_historical_recovery = false;
        if self
            .suspended_live_turn
            .as_ref()
            .is_some_and(|s| s.turn_id == already.turn_id)
            && let Some(suspended) = self.suspended_live_turn.take()
        {
            self.restore_suspended_turn_fields(suspended, Some(already.message_ids));
        } else {
            self.active_turn_id = Some(already.turn_id.clone());
            self.core.active_turn_message_ids = already.message_ids;
            self.hydrate_turn_open_segments(&already.turn_id);
        }
        emit_turn_running_dispatched(
            &self.evt_tx,
            &already.turn_id,
            already.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
    }

    async fn promote_uncertain_prompt(&mut self, u: UncertainPromptDispatch) {
        self.core.seen_prompt_ids.record(u.message_id.as_deref());
        self.reset_turn_accumulators();
        self.active_turn_id = Some(u.turn_id.clone());
        self.core.active_turn_message_ids = u.message_ids;
        emit_turn_running_dispatched(
            &self.evt_tx,
            &u.turn_id,
            u.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
    }

    async fn dispatch_queued_prompt(
        &mut self,
        next_q: QueuedDriverPrompt,
        fatal_on_any_err: bool,
    ) -> bool {
        let content_blocks =
            build_claude_content_blocks_async(next_q.prompt, self.cfg.attachments_dir.clone())
                .await;
        let user_frame = build_claude_user_frame(&self.session_id, content_blocks, false);
        if let Err(err) = crate::driver::write_prompt_to_shim(
            &self.shim,
            user_frame.to_string(),
            next_q.message_id.clone(),
            Some(next_q.turn_id.clone()),
        )
        .await
        {
            emit_prompt_delivery(
                &self.evt_tx,
                &next_q.turn_id,
                &next_q.message_ids,
                AgentMessageDeliveryStatus::Dropped,
                None,
            )
            .await;
            if fatal_on_any_err {
                self.core.drop_queued_prompts(&self.evt_tx).await;
                return false;
            }
            return !matches!(err, orbit_shim::ShimError::ChannelClosed);
        }
        self.reset_turn_accumulators();
        self.active_turn_id = Some(next_q.turn_id.clone());
        self.core.active_turn_message_ids = next_q.message_ids;
        emit_turn_running_dispatched(
            &self.evt_tx,
            &next_q.turn_id,
            next_q.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
        true
    }

    async fn ensure_autonomous_wakeup_if_idle(&mut self) {
        if self.active_turn_id.is_none() && self.autonomous_wakeup_turn_id.is_none() {
            let wake_tid = format!("wakeup_{}", Uuid::new_v4().simple());
            self.reset_turn_accumulators();
            self.autonomous_wakeup_turn_id = Some(wake_tid.clone());
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                    turn_id: wake_tid,
                    source: "background_task".into(),
                }))
                .await;
        }
    }

    async fn handle_command(&mut self, cmd: DriverCommand) -> bool {
        match cmd {
            DriverCommand::SendPrompt {
                turn_id,
                mut prompt,
                behavior,
                origin,
                message_ids,
                message_id,
                delivery_receipt,
            } => {
                if !self
                    .core
                    .check_send_prompt_entry(message_id.as_deref(), delivery_receipt.as_ref())
                {
                    return true;
                }
                let has_active_foreground = self.active_turn_id.is_some();
                let has_active_wakeup = self.autonomous_wakeup_turn_id.is_some();
                let has_pending_gates = !self.pending_perms.is_empty();
                let will_dispatch_immediately = !has_active_foreground
                    && !has_active_wakeup
                    && (!has_pending_gates || matches!(behavior, ActiveTurnBehavior::Interrupt));
                let will_agent_steer_immediately = (has_active_foreground || has_active_wakeup)
                    && matches!(behavior, ActiveTurnBehavior::Steer)
                    && origin != PromptOrigin::Human
                    && !has_pending_gates;

                if !has_active_foreground
                    && !has_active_wakeup
                    && self.core.uncertain_prompts.has_new_turn()
                    && !self
                        .core
                        .uncertain_prompts
                        .contains_message_id(message_id.as_deref())
                {
                    let blocking_tid = match self.core.resolve_pre_send_uncertain(&self.shim).await
                    {
                        UncertainPreSendResolution::Clear => None,
                        UncertainPreSendResolution::PromoteDeliveredAndQueue(u) => {
                            let tid = u.turn_id.clone();
                            self.promote_uncertain_prompt(u).await;
                            Some(tid)
                        }
                        UncertainPreSendResolution::StillInFlightQueueBehind {
                            blocking_turn_id,
                        } => Some(blocking_turn_id),
                    };
                    if let Some(blocking_tid) = blocking_tid {
                        self.core
                            .enqueue_prompt(
                                &self.evt_tx,
                                deferred_priority_for(behavior, origin),
                                QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id,
                                },
                                Some(blocking_tid),
                                delivery_receipt.as_ref(),
                                true,
                            )
                            .await;
                        return true;
                    }
                }
                if !will_dispatch_immediately && !will_agent_steer_immediately {
                    self.core.seen_prompt_ids.record(message_id.as_deref());
                    if let Some(ref receipt) = delivery_receipt {
                        receipt.acknowledge_deferred_in_queue(
                            message_id.clone(),
                            deferred_priority_for(behavior, origin),
                        );
                    }
                }
                self.user_interrupted = false;
                if self.inject_handoff_on_next_prompt {
                    self.inject_handoff_on_next_prompt = false;
                    if let Some(ctx) = self.pending_handoff_context.take()
                        && !ctx.trim().is_empty()
                        && !prompt.contains("[Prior Conversation Context in this Workspace]")
                    {
                        prompt = format!("{ctx}\n\n{prompt}");
                    }
                }
                if has_active_foreground || has_active_wakeup || has_pending_gates {
                    let blocking_tid_opt = self
                        .active_turn_id
                        .clone()
                        .or_else(|| self.autonomous_wakeup_turn_id.clone());
                    match behavior {
                        ActiveTurnBehavior::Queue => {
                            self.core
                                .enqueue_prompt(
                                    &self.evt_tx,
                                    DeferredPromptPriority::Queue,
                                    QueuedDriverPrompt {
                                        turn_id,
                                        prompt,
                                        message_ids,
                                        message_id,
                                    },
                                    blocking_tid_opt,
                                    None,
                                    false,
                                )
                                .await;
                            return true;
                        }
                        ActiveTurnBehavior::Interrupt => {
                            self.deny_pending_perms(true).await;
                            if has_active_foreground || has_active_wakeup {
                                self.send_interrupt_control_request(false).await;
                                self.core
                                    .enqueue_prompt(
                                        &self.evt_tx,
                                        DeferredPromptPriority::InterruptReplacement,
                                        QueuedDriverPrompt {
                                            turn_id,
                                            prompt,
                                            message_ids,
                                            message_id,
                                        },
                                        blocking_tid_opt,
                                        None,
                                        false,
                                    )
                                    .await;
                                return true;
                            }
                        }
                        ActiveTurnBehavior::Steer => {
                            if origin == PromptOrigin::Human {
                                self.core
                                    .enqueue_prompt(
                                        &self.evt_tx,
                                        DeferredPromptPriority::HumanSteer,
                                        QueuedDriverPrompt {
                                            turn_id,
                                            prompt,
                                            message_ids,
                                            message_id,
                                        },
                                        blocking_tid_opt,
                                        None,
                                        false,
                                    )
                                    .await;
                                if !has_pending_gates
                                    && (has_active_foreground || has_active_wakeup)
                                    && !self.steer_interrupt_sent_for_turn
                                {
                                    self.steer_interrupt_sent_for_turn = true;
                                    self.send_interrupt_control_request(false).await;
                                }
                                return true;
                            }
                            if has_pending_gates {
                                self.core
                                    .enqueue_prompt(
                                        &self.evt_tx,
                                        DeferredPromptPriority::Queue,
                                        QueuedDriverPrompt {
                                            turn_id,
                                            prompt,
                                            message_ids,
                                            message_id,
                                        },
                                        blocking_tid_opt,
                                        None,
                                        false,
                                    )
                                    .await;
                                return true;
                            }
                            let blocking_tid = self
                                .active_turn_id
                                .clone()
                                .unwrap_or_else(|| turn_id.clone());
                            let content_blocks = build_claude_content_blocks_async(
                                prompt,
                                self.cfg.attachments_dir.clone(),
                            )
                            .await;
                            let user_frame =
                                build_claude_user_frame(&self.session_id, content_blocks, true);
                            if let Err(err) = crate::driver::write_prompt_to_shim(
                                &self.shim,
                                user_frame.to_string(),
                                message_id.clone(),
                                Some(blocking_tid.clone()),
                            )
                            .await
                            {
                                if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                    self.core.uncertain_prompts.record(UncertainPromptDispatch {
                                        turn_id: blocking_tid.clone(),
                                        message_id: message_id.clone(),
                                        prompt: String::new(),
                                        message_ids: message_ids.clone(),
                                        rpc_key: None,
                                        rpc_u64: None,
                                        is_mid_turn_inject: true,
                                        codex_next_had_plan_collab: false,
                                    });
                                }
                                if let Some(ref receipt) = delivery_receipt {
                                    crate::driver::reject_prompt_receipt_for_shim_err(
                                        receipt, &err,
                                    );
                                }
                                if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                                    emit_prompt_delivery(
                                        &self.evt_tx,
                                        &blocking_tid,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Dropped,
                                        None,
                                    )
                                    .await;
                                    self.core
                                        .drop_all_pending_and_active_prompts(
                                            Some(blocking_tid.as_str()),
                                            &self.evt_tx,
                                        )
                                        .await;
                                    return false;
                                }
                                return true;
                            }
                            self.core.seen_prompt_ids.record(message_id.as_deref());
                            if let Some(ref receipt) = delivery_receipt {
                                receipt.acknowledge_without_activating(message_id);
                            }
                            self.core
                                .active_turn_message_ids
                                .extend(message_ids.iter().cloned());
                            emit_prompt_delivery(
                                &self.evt_tx,
                                &blocking_tid,
                                &message_ids,
                                AgentMessageDeliveryStatus::Dispatched,
                                None,
                            )
                            .await;
                            return true;
                        }
                    }
                }

                if self.forked_natively && !self.emitted_session_init {
                    self.pending_fork_first_prompt = Some(QueuedDriverPrompt {
                        turn_id: turn_id.clone(),
                        prompt: prompt.clone(),
                        message_ids: message_ids.clone(),
                        message_id: message_id.clone(),
                    });
                }

                let content_blocks =
                    build_claude_content_blocks_async(prompt, self.cfg.attachments_dir.clone())
                        .await;
                let user_frame = build_claude_user_frame(&self.session_id, content_blocks, false);
                if let Err(err) = crate::driver::write_prompt_to_shim(
                    &self.shim,
                    user_frame.to_string(),
                    message_id.clone(),
                    Some(turn_id.clone()),
                )
                .await
                {
                    if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                        self.core.uncertain_prompts.record(UncertainPromptDispatch {
                            turn_id: turn_id.clone(),
                            message_id: message_id.clone(),
                            prompt: String::new(),
                            message_ids: message_ids.clone(),
                            rpc_key: None,
                            rpc_u64: None,
                            is_mid_turn_inject: false,
                            codex_next_had_plan_collab: false,
                        });
                    }
                    if let Some(ref receipt) = delivery_receipt {
                        crate::driver::reject_prompt_receipt_for_shim_err(receipt, &err);
                    }
                    if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                        emit_prompt_delivery(
                            &self.evt_tx,
                            &turn_id,
                            &message_ids,
                            AgentMessageDeliveryStatus::Dropped,
                            None,
                        )
                        .await;
                        self.core.drop_queued_prompts(&self.evt_tx).await;
                        return false;
                    }
                    return true;
                }
                self.core.seen_prompt_ids.record(message_id.as_deref());
                self.reset_turn_accumulators();
                self.active_turn_id = Some(turn_id.clone());
                self.core.active_turn_message_ids = message_ids;
                if let Some(ref receipt) = delivery_receipt {
                    receipt
                        .acknowledge_on(message_id, &self.evt_tx, &turn_id)
                        .await;
                }
                let _ = self
                    .evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Running {
                        turn_id: turn_id.clone(),
                    }))
                    .await;
                emit_prompt_delivery(
                    &self.evt_tx,
                    &turn_id,
                    &self.core.active_turn_message_ids,
                    AgentMessageDeliveryStatus::Dispatched,
                    None,
                )
                .await;
            }
            DriverCommand::Interrupt => {
                self.user_interrupted = true;
                self.core.uncertain_prompts.clear();
                self.core.drop_queued_prompts(&self.evt_tx).await;
                self.deny_pending_perms(true).await;
                self.send_interrupt_control_request(true).await;
                if self.active_turn_id.is_none()
                    && self.autonomous_wakeup_turn_id.is_none()
                    && self.bg_wait_turn_id.take().is_some()
                {
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                        .await;
                }
            }
            DriverCommand::InterruptAndDrainQueue => {
                self.user_interrupted = false;
                self.deny_pending_perms(true).await;
                if self.active_turn_id.is_some() || self.autonomous_wakeup_turn_id.is_some() {
                    self.send_interrupt_control_request(false).await;
                } else if let Some(next_q) = self.core.pop_next_queued_prompt() {
                    return self.dispatch_queued_prompt(next_q, true).await;
                } else if self.bg_wait_turn_id.take().is_some() {
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                        .await;
                }
            }
            DriverCommand::SetMode { mode, ack } => {
                self.handle_runtime_settings(Some(mode), None, None, None, ack)
                    .await;
            }
            DriverCommand::SetConfig {
                model,
                effort,
                fast_mode,
                ack,
            } => {
                self.handle_runtime_settings(None, model, effort, fast_mode, ack)
                    .await;
            }
            DriverCommand::UpdateSettings {
                mode,
                model,
                effort,
                fast_mode,
                ack,
            } => {
                self.handle_runtime_settings(mode, model, effort, fast_mode, ack)
                    .await;
            }
            DriverCommand::ResolvePermission {
                request_id,
                decision,
                delivery_receipt,
            } => {
                self.resolve_permission(request_id, decision, delivery_receipt)
                    .await;
            }
            DriverCommand::ResolvePlanApproval {
                request_id,
                action,
                edited_plan_markdown,
                feedback,
                target_mode,
                delivery_receipt,
            } => {
                self.resolve_plan_approval(
                    request_id,
                    action,
                    edited_plan_markdown,
                    feedback,
                    target_mode,
                    delivery_receipt,
                )
                .await;
            }
            DriverCommand::AnswerQuestion {
                request_id,
                answers,
            } => {
                self.answer_question(request_id, answers).await;
            }
            DriverCommand::ConfirmUncertainPrompt {
                turn_id,
                message_id,
                dispatched_after_seq,
                receipt,
            } => {
                let fallback_tid = self
                    .active_turn_id
                    .clone()
                    .or_else(|| self.autonomous_wakeup_turn_id.clone());
                match self
                    .core
                    .begin_confirm_uncertain_prompt(
                        &self.shim,
                        &self.evt_tx,
                        &turn_id,
                        &message_id,
                        dispatched_after_seq,
                        fallback_tid.as_deref(),
                        receipt,
                    )
                    .await
                {
                    ConfirmUncertainStep::Done => {}
                    ConfirmUncertainStep::PromoteAndFinish { dispatch, receipt } => {
                        self.promote_uncertain_prompt(dispatch).await;
                        if !self
                            .core
                            .finish_confirm_uncertain_prompt(receipt, &self.evt_tx)
                            .await
                        {
                            return false;
                        }
                    }
                    ConfirmUncertainStep::FatalExit => return false,
                }
            }
            DriverCommand::QueryWriteStatus { keys, receipt } => {
                handle_query_write_status(&self.shim, &keys, receipt).await;
            }
            DriverCommand::Shutdown => {
                let _ = self.shim.kill().await;
                return false;
            }
        }
        true
    }

    async fn handle_shim_frame(&mut self, frame: ShimFrame) -> bool {
        let frame_seq = frame.seq();
        if !matches!(frame, ShimFrame::StdoutLine { .. }) {
            self.core
                .begin_frame_boundary(frame_seq, &self.evt_tx)
                .await;
        }
        match frame {
            ShimFrame::StdoutLine { line, .. } => self.handle_stdout_line(line, frame_seq).await,
            ShimFrame::Exited { code } => {
                crate::driver::fail_control_ops_on_exit(
                    code,
                    &mut self.core.rpc_registry,
                    &mut self.pending_control_batches,
                    &self.core.failed_control_settlements,
                    self.core.pending_frame_boundary,
                )
                .await;
                self.core
                    .drop_all_pending_and_active_prompts(
                        self.active_turn_id.as_deref(),
                        &self.evt_tx,
                    )
                    .await;
                let _ = self.evt_tx.send(DriverEvent::Exited { code }).await;
                self.core.flush_frame_boundary_if_safe(&self.evt_tx).await;
                false
            }
            _ => true,
        }
    }

    async fn handle_stdout_line(&mut self, line: String, frame_seq: Option<u64>) -> bool {
        let parsed_pre = serde_json::from_str::<Value>(&line).ok();
        if self.active_turn_id.is_none()
            && self.autonomous_wakeup_turn_id.is_none()
            && self.core.uncertain_prompts.has_new_turn()
            && let Some(ref val_pre) = parsed_pre
        {
            let ev_pre = val_pre.get("type").and_then(|v| v.as_str()).unwrap_or("");
            let is_root = val_pre.get("parent_tool_use_id").is_none_or(Value::is_null);
            let needs_frame_attr = matches!(ev_pre, "result")
                || (is_root && matches!(ev_pre, "stream_event" | "assistant"));
            if needs_frame_attr {
                match self
                    .core
                    .resolve_frame_uncertain_prompt(&self.shim, &self.evt_tx, frame_seq, line)
                    .await
                {
                    FrameUncertainStep::Proceed(_) => {}
                    FrameUncertainStep::Promote { dispatch, .. } => {
                        self.promote_uncertain_prompt(dispatch).await;
                    }
                    FrameUncertainStep::DeferredContinue => return true,
                    FrameUncertainStep::FatalExit => return false,
                }
            }
        }
        self.core
            .begin_frame_boundary(frame_seq, &self.evt_tx)
            .await;
        if let Some(switched) = self.core.reattach_router.take_turn_for_frame(
            self.core.pending_frame_boundary,
            self.active_turn_id.as_deref(),
        ) {
            self.activate_reattach_turn(switched.prompt, switched.historical_recovery)
                .await;
        }
        let Some(val) = parsed_pre else {
            return true;
        };
        let Some(frame_type) = val.get("type").and_then(|v| v.as_str()) else {
            return true;
        };
        match frame_type {
            "system" => self.handle_system_frame(&val).await,
            "stream_event" => {
                self.handle_stream_event(&val).await;
                true
            }
            "assistant" => {
                self.handle_assistant_frame(&val).await;
                true
            }
            "user" => {
                self.handle_user_frame(&val).await;
                true
            }
            "control_request" => {
                let effective_tid = self
                    .active_turn_id
                    .clone()
                    .or_else(|| self.autonomous_wakeup_turn_id.clone());
                let extra_plan_roots =
                    crate::plan_approval::extra_plan_roots_from_session_env(&self.cfg.extra_env);
                handle_claude_control_request_with_extra_roots(
                    &val,
                    &self.current_mode,
                    &self.cfg.cwd,
                    self.last_plan_file_path.as_deref(),
                    self.last_assistant_text.as_deref(),
                    &extra_plan_roots,
                    &effective_tid,
                    self.core.pending_frame_boundary,
                    &self.shim,
                    &mut self.pending_perms,
                    &mut self.pending_perm_order,
                    &self.core.resolved_perms,
                    &self.evt_tx,
                )
                .await;
                true
            }
            "control_response" => self.handle_control_response(&val).await,
            "result" => self.handle_result_frame(&val).await,
            _ => true,
        }
    }

    async fn handle_system_frame(&mut self, val: &Value) -> bool {
        let subtype = val.get("subtype").and_then(|v| v.as_str()).unwrap_or("");
        match subtype {
            "init" => {
                if let Some(sid) = val.get("session_id").and_then(|v| v.as_str())
                    && !sid.is_empty()
                {
                    if self.forked_natively && self.cfg.fork_from_session_id.as_deref() == Some(sid)
                    {
                        tracing::warn!(
                            agent_id = %self.cfg.agent_id,
                            parent_session_id = %sid,
                            "Claude --fork-session returned parent session_id; killing shim to protect parent session"
                        );
                        let _ = self.shim.kill().await;
                        if self.cfg.native_fork_only {
                            return false;
                        }
                        let fresh_id = Uuid::new_v4().to_string();
                        match spawn_claude_shim_and_init(
                            &self.cfg,
                            ClaudeSessionStartMode::Fresh(&fresh_id),
                        )
                        .await
                        {
                            Ok((fresh_shim, fast_notice)) => {
                                self.shim = fresh_shim;
                                self.result_usage_tracker.reset_for_fresh_process();
                                self.forked_natively = false;
                                self.session_id = fresh_id;
                                self.emitted_session_init = true;
                                self.session_model = self
                                    .cfg
                                    .model
                                    .as_deref()
                                    .map(str::trim)
                                    .filter(|s| !s.is_empty())
                                    .map(ToOwned::to_owned);
                                self.inject_handoff_on_next_prompt = true;
                                let _ = self
                                    .evt_tx
                                    .send(DriverEvent::SessionInitialized {
                                        persistence_ref: self.session_id.clone(),
                                        model: self.cfg.model.clone(),
                                    })
                                    .await;
                                if let Some(notice) = fast_notice {
                                    let _ = self
                                        .evt_tx
                                        .send(DriverEvent::Notice {
                                            level: "info".into(),
                                            message: notice,
                                        })
                                        .await;
                                }
                                let _ = self
                                    .evt_tx
                                    .send(DriverEvent::Notice {
                                        level: "info".into(),
                                        message: "Native Claude session fork returned parent session ID; started a fresh session with conversation context restored.".into(),
                                    })
                                    .await;
                                if let Some(orig_q) = self.pending_fork_first_prompt.take() {
                                    self.inject_handoff_on_next_prompt = false;
                                    let wire_prompt = if let Some(ctx) =
                                        self.pending_handoff_context.take()
                                        && !ctx.trim().is_empty()
                                        && !orig_q.prompt.contains(
                                            "[Prior Conversation Context in this Workspace]",
                                        ) {
                                        format!("{ctx}\n\n{}", orig_q.prompt)
                                    } else {
                                        orig_q.prompt
                                    };
                                    let blocks = build_claude_content_blocks_async(
                                        wire_prompt,
                                        self.cfg.attachments_dir.clone(),
                                    )
                                    .await;
                                    let frame =
                                        build_claude_user_frame(&self.session_id, blocks, false);
                                    if self.shim.write_stdin_line(frame.to_string()).await.is_err()
                                    {
                                        let dropped =
                                            std::mem::take(&mut self.core.active_turn_message_ids);
                                        emit_prompt_delivery(
                                            &self.evt_tx,
                                            &orig_q.turn_id,
                                            &dropped,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                        self.core.drop_queued_prompts(&self.evt_tx).await;
                                        return false;
                                    }
                                }
                            }
                            Err(e) => {
                                let _ = self
                                    .evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                        message: format!(
                                            "Claude native fork returned parent session ID; fresh session fallback failed: {e}"
                                        ),
                                        recoverable: true,
                                    }))
                                    .await;
                                return false;
                            }
                        }
                    } else if !self.emitted_session_init
                        || sid != self.session_id
                        || !self.emitted_model_known
                    {
                        let model = val
                            .get("model")
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(ToOwned::to_owned);
                        if !self.emitted_session_init || sid != self.session_id || model.is_some() {
                            self.session_id = sid.to_string();
                            self.emitted_session_init = true;
                            self.pending_fork_first_prompt = None;
                            if let Some(ref m) = model {
                                self.emitted_model_known = true;
                                self.session_model = Some(m.clone());
                            }
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::SessionInitialized {
                                    persistence_ref: self.session_id.clone(),
                                    model,
                                })
                                .await;
                        }
                        let slash_cmds = parse_claude_init_slash_commands(val);
                        if !slash_cmds.is_empty() {
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::SessionCommandsUpdated {
                                    commands: slash_cmds,
                                })
                                .await;
                        }
                    }
                }
            }
            "task_started" => self.handle_task_started(val).await,
            "task_updated" | "task_progress" => self.handle_task_progress(val).await,
            "task_notification" => self.handle_task_notification(val).await,
            "status" => {
                if val.get("status").and_then(|v| v.as_str()) == Some("compacting") {
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::Notice {
                            level: "compaction_live".into(),
                            message: "Compacting context…".into(),
                        })
                        .await;
                }
            }
            "compact_boundary" => {
                let meta = val.get("compact_metadata");
                let is_auto = meta
                    .and_then(|m| m.get("trigger"))
                    .and_then(|v| v.as_str())
                    .is_some_and(|s| s.eq_ignore_ascii_case("auto"));
                let pre_tokens = meta
                    .and_then(|m| m.get("pre_tokens"))
                    .and_then(|v| v.as_u64())
                    .filter(|&n| n > 0);
                let base = if is_auto {
                    "Context compacted automatically"
                } else {
                    "Context compacted"
                };
                let message = match pre_tokens {
                    Some(n) if n >= 1_000_000 => {
                        format!("{base} (from {:.1}M tokens)", n as f64 / 1_000_000.0)
                    }
                    Some(n) if n >= 1_000 => format!("{base} (from {}k tokens)", (n + 500) / 1_000),
                    Some(n) => format!("{base} (from {n} tokens)"),
                    None => base.to_string(),
                };
                let _ = self
                    .evt_tx
                    .send(DriverEvent::Notice {
                        level: "compaction".into(),
                        message,
                    })
                    .await;
                self.last_call_prompt_tokens = None;
                let _ = self
                    .evt_tx
                    .send(DriverEvent::ContextTelemetry {
                        prompt_tokens: 0,
                        context_window_tokens: None,
                    })
                    .await;
            }
            _ => {}
        }
        true
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_claude_actor(
    cfg: SessionLaunchConfig,
    session_id: String,
    shim: orbit_shim::ShimClient,
    is_reattached: bool,
    forked_natively: bool,
    inject_handoff_on_next_prompt: bool,
    fork_fallback_notice: Option<String>,
    startup_fast_notice: Option<String>,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    let mut emitted_session_init = false;
    let emitted_model_known = cfg.model.as_deref().is_some_and(|s| !s.trim().is_empty());
    let session_model = cfg
        .model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    if !forked_natively {
        let _ = evt_tx
            .send(DriverEvent::SessionInitialized {
                persistence_ref: session_id.clone(),
                model: if is_reattached {
                    None
                } else {
                    cfg.model.clone()
                },
            })
            .await;
        emitted_session_init = true;
    }
    for notice in [fork_fallback_notice, startup_fast_notice]
        .into_iter()
        .flatten()
    {
        let _ = evt_tx
            .send(DriverEvent::Notice {
                level: "info".into(),
                message: notice,
            })
            .await;
    }
    if !is_reattached || cfg.persisted_initializing {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }

    let rpc_registry = SessionRpcRegistry::from_session_config(&cfg, &shim, is_reattached);
    let next_ctrl_id: i64 = rpc_registry.initial_next_rpc_id(is_reattached, 1000, 2);
    let active_turn_id = is_reattached
        .then(|| cfg.persisted_active_turn_id.clone())
        .flatten();
    let Some(mut core) = ActorRuntimeCore::init_for_session(
        "Claude",
        &cfg,
        &shim,
        is_reattached,
        rpc_registry,
        active_turn_id.as_deref(),
        &evt_tx,
    )
    .await
    else {
        return;
    };

    let mut active_msg_id: String = "claude_msg_0".into();
    let mut streamed_blocks: HashMap<u64, (String, String)> = HashMap::new();
    let mut emitted_text_in_turn = false;
    let mut reattach_guard = ReattachSegmentGuard::default();
    let mut deferred_open_segments = DeferredOpenSegments::default();
    let mut pending_perms: HashMap<String, PendingClaudePerm> = HashMap::new();
    let mut pending_perm_order: VecDeque<String> = VecDeque::new();
    let mut bg_wait_turn_id: Option<String> = None;
    let mut bg_bash_tasks: HashMap<String, (String, ToolCallDetail, BackgroundTaskInfo)> =
        HashMap::new();
    let mut bg_tool_use_to_task: HashMap<String, String> = HashMap::new();
    let mut bg_tool_uses: HashMap<String, BackgroundTaskInfo> = HashMap::new();

    if is_reattached {
        let reattach_boot_seq = crate::driver::resolve_reattach_replay_bounds(
            is_reattached,
            cfg.shim_after_seq,
            cfg.shim_seq_tracker.load(Ordering::Relaxed),
            shim.attach_ack_seq().unwrap_or(0),
        )
        .0;
        for (mid, text) in &cfg.persisted_open_assistant_segments {
            if !mid.is_empty() {
                let prov = cfg
                    .persisted_reattach_state
                    .open_segment_provenance
                    .get(mid);
                let is_ambig = prov.is_some_and(|p| p.ambiguous_ring_evicted_legacy);
                let first_seq = prov.map(|p| p.effective_first_seq()).unwrap_or(0);
                if let Some((base_id, idx_str)) = mid.rsplit_once('_')
                    && let Ok(idx) = idx_str.parse::<u64>()
                    && !base_id.is_empty()
                {
                    if active_msg_id == "claude_msg_0" || !is_ambig {
                        active_msg_id = base_id.to_string();
                    }
                    if !is_ambig && first_seq > reattach_boot_seq {
                        deferred_open_segments.insert(mid.clone(), text.clone());
                        continue;
                    }
                    if !is_ambig {
                        streamed_blocks.insert(idx, ("text".into(), text.clone()));
                        emitted_text_in_turn = true;
                    }
                } else if !is_ambig && first_seq > reattach_boot_seq {
                    deferred_open_segments.insert(mid.clone(), text.clone());
                }
            }
        }
        reattach_guard =
            ReattachSegmentGuard::new(&cfg.persisted_reattach_state.open_segment_provenance);
        hydrate_reattached_claude_bg_tasks(
            &cfg.persisted_running_bg_tasks,
            &mut core.tool_cache,
            &mut bg_bash_tasks,
            &mut bg_tool_use_to_task,
            &mut bg_tool_uses,
        );
        if active_turn_id.is_none() {
            let empty_declared = HashMap::new();
            let waiting_on = claude_waiting_summary(&bg_bash_tasks, &empty_declared);
            if !waiting_on.is_empty() {
                let wait_tid = format!("bgwait_{}", Uuid::new_v4().simple());
                if cfg.persisted_bg_wait {
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Waiting {
                            turn_id: Some(wait_tid.clone()),
                            waiting_on,
                        }))
                        .await;
                }
                bg_wait_turn_id = Some(wait_tid);
            } else if cfg.persisted_bg_wait {
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                    .await;
            }
        }
        for p in &cfg.persisted_reattach_state.persisted_pending_permissions {
            if p.resolved {
                core.resolved_perms.record(
                    p.provider_rpc_id_json.clone(),
                    p.source_shim_seq,
                    p.request_id.clone(),
                );
                continue;
            }
            if let Ok(control_request_id) = serde_json::from_str::<String>(&p.provider_rpc_id_json)
                && !control_request_id.is_empty()
            {
                let route: Value =
                    serde_json::from_str(&p.provider_routing_json).unwrap_or(Value::Null);
                pending_perms.insert(
                    p.request_id.clone(),
                    PendingClaudePerm {
                        control_request_id,
                        tool_use_id: route
                            .get("tool_use_id")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_string(),
                        original_input: route
                            .get("original_input")
                            .cloned()
                            .unwrap_or_else(|| json!({})),
                        permission_suggestions: route
                            .get("permission_suggestions")
                            .cloned()
                            .unwrap_or_else(|| json!([])),
                        is_question: false,
                        question_texts: Vec::new(),
                        original_plan_markdown: route
                            .get("original_plan_markdown")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_string(),
                        source_shim_seq: p.source_shim_seq,
                    },
                );
                if !pending_perm_order.contains(&p.request_id) {
                    pending_perm_order.push_back(p.request_id.clone());
                }
            }
        }
    }

    let mut state = ClaudeActorState {
        pending_handoff_context: cfg.fallback_handoff_context.clone(),
        confirmed_fast_mode: cfg.fast_mode,
        active_fast_mode: cfg.fast_mode,
        current_mode: cfg.mode.clone(),
        cfg,
        session_id,
        shim,
        is_reattached,
        forked_natively,
        inject_handoff_on_next_prompt,
        evt_tx,
        core,
        emitted_session_init,
        emitted_model_known,
        session_model,
        pending_fork_first_prompt: None,
        next_ctrl_id,
        pending_control_batches: HashMap::new(),
        pending_plan_mode_switches: HashMap::new(),
        active_turn_id,
        active_msg_id,
        streamed_blocks,
        emitted_text_in_turn,
        reattach_guard,
        deferred_open_segments,
        suspended_live_turn: None,
        last_call_prompt_tokens: None,
        root_turn_model: None,
        turn_step_usage: ClaudeStepUsage::default(),
        result_usage_tracker: ClaudeResultUsageTracker::new(is_reattached),
        managed_dispatches: HashSet::new(),
        pending_perms,
        pending_perm_order,
        autonomous_wakeup_turn_id: None,
        bg_wait_turn_id,
        user_interrupted: false,
        steer_interrupt_sent_for_turn: false,
        declared_tasks: HashMap::new(),
        tool_use_to_task: HashMap::new(),
        bg_bash_tasks,
        bg_tool_use_to_task,
        bg_tool_uses,
        pending_fast_mode_reqs: HashMap::new(),
        last_plan_file_path: None,
        last_assistant_text: None,
    };

    if state.is_reattached
        && state.active_turn_id.is_none()
        && state.autonomous_wakeup_turn_id.is_none()
        && state.pending_perms.is_empty()
    {
        if let Some(already) = state
            .core
            .reattach_router
            .pop_ready_at_boot(state.core.boot_seq)
        {
            state.activate_reattach_turn(already, false).await;
        } else if !state.core.is_replaying()
            && !state.core.uncertain_prompts.has_new_turn()
            && let Some(next_q) = state.core.pop_next_queued_prompt()
            && !state.dispatch_queued_prompt(next_q, true).await
        {
            return;
        }
    }

    loop {
        state.core.flush_frame_boundary_if_safe(&state.evt_tx).await;
        if !state.core.is_replaying() {
            state
                .core
                .reconcile_reattach_control_if_due(&state.shim, &state.evt_tx, |tf, tv| {
                    apply_settled_claude_control_field(
                        tf,
                        tv,
                        &mut state.current_mode,
                        &mut state.emitted_model_known,
                        &mut state.session_model,
                        &mut state.active_fast_mode,
                        &mut state.confirmed_fast_mode,
                    )
                })
                .await;
            if state.suspended_live_turn.is_some()
                && (state.active_turn_id.is_none() || state.core.active_turn_is_historical_recovery)
                && let Some(suspended) = state.suspended_live_turn.take()
            {
                state.core.active_turn_is_historical_recovery = false;
                let tid = state.restore_suspended_turn_fields(suspended, None);
                emit_turn_activated(&state.evt_tx, &tid, None).await;
            }
            if state.core.boot_deferred_drain_pending {
                state.core.boot_deferred_drain_pending = false;
                if state.active_turn_id.is_none()
                    && state.autonomous_wakeup_turn_id.is_none()
                    && state.pending_perms.is_empty()
                    && !state.core.reattach_router.has_pending_turns()
                    && let Some(next_q) = state.core.pop_next_queued_prompt()
                    && !state.dispatch_queued_prompt(next_q, true).await
                {
                    break;
                }
            }
        }
        let Some(reattach_ready_before_rx) = state
            .core
            .check_reattach_ready_before_rx(&state.shim, &state.evt_tx)
            .await
        else {
            break;
        };
        let reattach_retry_at = state.core.reattach_control_reconcile.retry_deadline();
        let uncertain_wake_at = state.core.sync_uncertain_wake_deadline(
            state.active_turn_id.is_none() && state.autonomous_wakeup_turn_id.is_none(),
        );
        let settlement_retry_at = state.core.sync_settlement_retry_deadline();
        tokio::select! {
            _ = wait_deadline(reattach_retry_at), if reattach_retry_at.is_some() => {}
            _ = wait_deadline(uncertain_wake_at), if uncertain_wake_at.is_some() => {
                match state.core.step_uncertain_wake(&state.shim, &state.evt_tx).await {
                    UncertainWakeStep::Done => {}
                    UncertainWakeStep::Promote { dispatch, drain_after } => {
                        state.promote_uncertain_prompt(dispatch).await;
                        if drain_after
                            && !state
                                .core
                                .drain_pending_attribution("wake", None, None, &state.evt_tx)
                                .await
                        {
                            break;
                        }
                    }
                    UncertainWakeStep::DispatchQueued(next_q) => {
                        if !state.dispatch_queued_prompt(next_q, false).await {
                            break;
                        }
                    }
                    UncertainWakeStep::FatalExit => break,
                }
            }
            maybe_cmd = cmd_rx.recv(), if state.core.can_accept_commands() => {
                let Some(cmd) = maybe_cmd else {
                    break;
                };
                if !state.handle_command(cmd).await {
                    break;
                }
            }
            maybe_frame = async {
                if !state.core.ready_replay_frames.is_empty() || reattach_ready_before_rx {
                    None
                } else {
                    state.shim.rx.recv().await
                }
            } => {
                let frame = match state
                    .core
                    .resolve_next_shim_frame(
                        &state.shim,
                        reattach_ready_before_rx,
                        maybe_frame,
                        &state.evt_tx,
                    )
                    .await
                {
                    NextShimFrameAction::Frame(f) => f,
                    NextShimFrameAction::Skip => continue,
                    NextShimFrameAction::FatalFailClosed => break,
                    NextShimFrameAction::Eof => {
                        match state.core.step_eof_pending_attribution(&state.shim).await {
                            EofAttributionStep::ContinueReplay { promote } => {
                                if let Some(u) = promote {
                                    state.promote_uncertain_prompt(u).await;
                                }
                                continue;
                            }
                            EofAttributionStep::ProceedExit { promote_before_drop } => {
                                if let Some(u) = promote_before_drop {
                                    state.promote_uncertain_prompt(u).await;
                                }
                                state
                                    .core
                                    .drop_all_pending_and_active_prompts(
                                        state.active_turn_id.as_deref(),
                                        &state.evt_tx,
                                    )
                                    .await;
                                break;
                            }
                        }
                    }
                };
                let frame = match state
                    .core
                    .step_frame_pending_attribution(&state.shim, frame, &state.evt_tx)
                    .await
                {
                    FrameAttributionStep::Proceed(f) => f,
                    FrameAttributionStep::HandledContinue => continue,
                    FrameAttributionStep::PromoteAndDrain { dispatch, frame } => {
                        state.promote_uncertain_prompt(dispatch).await;
                        if !state
                            .core
                            .drain_pending_attribution("frame", Some(frame), None, &state.evt_tx)
                            .await
                        {
                            break;
                        }
                        continue;
                    }
                    FrameAttributionStep::FatalExit => break,
                };
                if !state.handle_shim_frame(frame).await {
                    break;
                }
            }
            _ = wait_deadline(settlement_retry_at), if settlement_retry_at.is_some() => {
                state
                    .core
                    .retry_failed_control_settlements(&state.shim, &state.evt_tx, |tf, tv| {
                        apply_settled_claude_control_field(
                            tf,
                            tv,
                            &mut state.current_mode,
                            &mut state.emitted_model_known,
                            &mut state.session_model,
                            &mut state.active_fast_mode,
                            &mut state.confirmed_fast_mode,
                        )
                    })
                    .await;
            }
        }
    }
}

pub fn map_claude_tool_detail(
    name: &str,
    input: &Value,
    output_preview: Option<String>,
) -> ToolCallDetail {
    match name {
        "Bash" => ToolCallDetail::Shell {
            command: input
                .get("command")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            cwd: None,
            exit_code: None,
            output_preview,
        },
        "Read" => ToolCallDetail::FileRead {
            path: input
                .get("file_path")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            start_line: input
                .get("offset")
                .and_then(|v| v.as_u64())
                .map(|n| n as u32),
            end_line: input
                .get("limit")
                .and_then(|v| v.as_u64())
                .map(|n| n as u32),
        },
        "Edit" | "Write" | "MultiEdit" => {
            let path = input
                .get("file_path")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let diff = match (
                input.get("old_string").and_then(|v| v.as_str()),
                input.get("new_string").and_then(|v| v.as_str()),
            ) {
                (Some(o), Some(n)) => crate::build_compact_unified_diff(&path, o, n),
                _ => None,
            };
            ToolCallDetail::FileEdit {
                path,
                unified_diff: diff,
            }
        }
        "Grep" | "Glob" => ToolCallDetail::Search {
            query: input
                .get("pattern")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            scope: input
                .get("path")
                .and_then(|v| v.as_str())
                .map(ToOwned::to_owned),
        },
        name if crate::managed_dispatch::is_launch(name) => {
            crate::managed_dispatch::detail(input, &Value::Null, None)
        }
        "Task" | "Agent" => ToolCallDetail::Subagent {
            child_agent_id: None,
            role: input
                .get("description")
                .or_else(|| input.get("subagent_type"))
                .and_then(|v| v.as_str())
                .unwrap_or("subagent")
                .to_string(),
            prompt_preview: input
                .get("prompt")
                .and_then(|v| v.as_str())
                .map(|s| truncate_claude(s, 240))
                .unwrap_or_default(),
            provider: Some(ProviderKind::ClaudeCode),
            model: input
                .get("model")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("inherit"))
                .map(ToOwned::to_owned),
            error_preview: None,
        },
        _ => ToolCallDetail::Generic {
            tool_name: name.to_string(),
            arguments_json: input.to_string(),
        },
    }
}

fn truncate_claude(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        let mut out: String = s.chars().take(max_chars).collect();
        out.push_str("...");
        out
    }
}

pub(crate) fn parse_claude_init_slash_commands(
    val: &Value,
) -> Vec<orbit_protocol::ProviderSlashCommand> {
    let Some(arr) = val.get("slash_commands").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for item in arr.iter().take(64) {
        let (raw_name, desc, hint) = match item {
            Value::String(s) => (s.as_str(), "", None),
            Value::Object(map) => {
                let Some(n) = map.get("name").and_then(Value::as_str) else {
                    continue;
                };
                let d = map.get("description").and_then(Value::as_str).unwrap_or("");
                let h = map
                    .get("argument_hint")
                    .or_else(|| map.get("argumentHint"))
                    .and_then(Value::as_str);
                (n, d, h)
            }
            _ => continue,
        };
        let clean = raw_name.trim().trim_start_matches('/').trim();
        if clean.is_empty() || clean.len() > 64 || clean.chars().any(char::is_control) {
            continue;
        }
        if !seen.insert(clean.to_ascii_lowercase()) {
            continue;
        }
        out.push(orbit_protocol::ProviderSlashCommand {
            name: clean.to_string(),
            description: truncate_claude(desc.trim(), 240),
            argument_hint: hint
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| truncate_claude(s, 120)),
        });
    }
    out
}

#[cfg(test)]
mod tests;
