//! Antigravity ACP session actor loop, shim frame/reattach routing, and command handling.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::time::{Duration, Instant};

use chrono::{DateTime, Utc};
use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, BackgroundTaskInfo, QuestionItem,
    ReasoningEffort, SessionMode, ToolCallDetail, ToolCallStatus,
};
use orbit_shim::ShimFrame;
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use tracing::{info, warn};

use super::*;
use crate::agy_watcher::{AgyBrainWatcher, AgyWatchHandle};
use crate::attachments::{AcpPromptMediaCaps, build_acp_prompt_blocks_async};
use crate::driver::{
    ActorRuntimeCore, ConfirmUncertainStep, ControlCommandReceipt, ControlOpWireKind,
    DeferredPromptPriority, DriverCommand, DriverEvent, EofAttributionStep, FrameAttributionStep,
    FrameUncertainStep, NextShimFrameAction, PendingControlBatch, PlannedControlStep,
    PromptDeliveryReceipt, PromptOrigin, QueuedDriverPrompt, RpcId, SessionLaunchConfig,
    SessionRpcRegistry, ToolCallCache, UncertainPreSendResolution, UncertainPromptDispatch,
    UncertainWakeStep, deferred_priority_for, emit_prompt_delivery, emit_turn_activated,
    emit_turn_running_dispatched, handle_query_write_status, submit_planned_control_batch,
    wait_deadline,
};

pub(super) enum AgySettingEffect {
    Mode(SessionMode),
    ModelConfig {
        requested_model: Option<String>,
        requested_effort: Option<ReasoningEffort>,
        next_base_model: Option<String>,
        next_effort: Option<ReasoningEffort>,
    },
    FastMode(bool),
}

pub(super) struct AgyPromptDispatchOpts {
    pub(super) apply_session_handoff: bool,
    pub(super) apply_interrupted_handoff: bool,
    pub(super) begin_wakeup_tools: bool,
    pub(super) record_concurrent_key: bool,
    pub(super) record_seen_prompt_id: bool,
    pub(super) drop_superseded_on_closed: bool,
    pub(super) emit_exited_on_fatal: bool,
    pub(super) fatal_on_any_err: bool,
    pub(super) drop_queued_on_closed: bool,
    pub(super) record_uncertain_on_timeout: bool,
}

pub(super) struct AgyActorState {
    pub(super) cfg: SessionLaunchConfig,
    pub(super) shim: orbit_shim::ShimClient,
    pub(super) is_reattached: bool,
    pub(super) evt_tx: mpsc::Sender<DriverEvent>,
    pub(super) core: ActorRuntimeCore,
    pub(super) agy_data_dir: PathBuf,
    pub(super) session_id: String,
    pub(super) available_model_ids: HashSet<String>,
    pub(super) canonical_base_ids: HashSet<String>,
    pub(super) active_effort: Option<ReasoningEffort>,
    pub(super) current_base_model: Option<String>,
    pub(super) mode: SessionMode,
    pub(super) next_rpc_id: i64,
    pub(super) pending_rpcs: HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    pub(super) inject_handoff_on_next_prompt: bool,
    pub(super) prompt_media_caps: AcpPromptMediaCaps,
    pub(super) recovered_missing_trajectory: bool,
    pub(super) pending_handoff_context: Option<String>,
    pub(super) deferred_shim_frames: VecDeque<ShimFrame>,
    pub(super) reattach_boot_seq: u64,
    pub(super) active_turn_id: Option<String>,
    pub(super) reattached_turn_in_flight: bool,
    pub(super) active_prompt_rpc_key: Option<String>,
    pub(super) pending_fast_mode_rpcs: HashMap<String, bool>,
    pub(super) last_dispatched_prompt: Option<QueuedDriverPrompt>,
    pub(super) seg_state: AgyStreamSegmentState,
    pub(super) pending_perms: HashMap<String, PendingPerm>,
    pub(super) pending_plan_mode_switches: HashMap<String, PendingAgyPlanModeSwitch>,
    pub(super) pending_control_batches: HashMap<String, PendingControlBatch<AgySettingEffect>>,
    pub(super) pending_elicits: HashMap<String, PendingElicitation>,
    pub(super) pending_gate_order: VecDeque<String>,
    pub(super) superseded_prompt_rpcs: VecDeque<SupersededAgyPrompt>,
    pub(super) concurrently_dispatched_rpc_keys: HashSet<String>,
    pub(super) busy_retry_counts: HashMap<String, u32>,
    pub(super) subagent_monitors: HashMap<String, AgySubagentMonitorEntry>,
    pub(super) transcript_monitor: AgyTranscriptMonitor,
    pub(super) live_checkpoint_probe: AgyLiveCheckpointProbe,
    pub(super) wakeup_tools: WakeupToolRegistry,
    pub(super) bg_tracker: BackgroundTaskTracker,
    pub(super) autonomous_waiting_summary: Option<orbit_protocol::AgentWaitingSummary>,
    pub(super) last_foreground_wait_summary: Option<orbit_protocol::AgentWaitingSummary>,
    pub(super) autonomous_turn_id: Option<String>,
    pub(super) autonomous_wakeup_source: Option<String>,
    pub(super) foreground_bg_wait: bool,
    pub(super) last_acp_update_at: Option<Instant>,
    pub(super) user_interrupted: bool,
    pub(super) turn_was_cancelled: bool,
    pub(super) cancelling_active_turn: bool,
    pub(super) cancel_deadline: Option<tokio::time::Instant>,
    pub(super) pending_cancelled_partial_reply: Option<String>,
    pub(super) pending_interrupted_reply_handoff: Option<String>,
    pub(super) committed_turns: Vec<(String, String)>,
    pub(super) current_turn_user_prompt: Option<String>,
    pub(super) reset_session_on_cancel: bool,
    pub(super) last_stderr_notice: HashMap<&'static str, Instant>,
    pub(super) pending_self_heal: Option<PendingSelfHeal>,
    pub(super) consecutive_self_heals: u32,
    pub(super) last_ask_question_raw: Option<Vec<QuestionItem>>,
    pub(super) replay_filter: PostWakeupAcpReplayFilter,
    pub(super) brain_watch: AgyWatchHandle,
    pub(super) last_maintenance_poll: Instant,
    pub(super) suspended_live_turn: Option<SuspendedAgyLiveTurn>,
}

fn apply_agy_settled_control_field(
    tf: &str,
    tv: &str,
    canonical_base_ids: &HashSet<String>,
    mode: &mut SessionMode,
    current_base_model: &mut Option<String>,
    active_effort: &mut Option<ReasoningEffort>,
    fast_mode: &mut bool,
) -> Option<SessionMode> {
    match tf {
        "mode" => serde_json::from_str::<SessionMode>(tv).ok().inspect(|md| {
            *mode = md.clone();
        }),
        "model" if !tv.is_empty() => {
            *current_base_model = Some(normalize_agy_base_model_id(tv, canonical_base_ids));
            None
        }
        "effort" => {
            if let Ok(eff) = serde_json::from_str::<ReasoningEffort>(tv) {
                *active_effort = Some(eff);
            }
            None
        }
        "fast_mode" => {
            *fast_mode = tv == "true" || tv == "1";
            None
        }
        _ => None,
    }
}

impl AgyActorState {
    pub(super) fn refresh_brain_watch_targets(&mut self) {
        self.brain_watch.set_targets(collect_agy_watch_targets(
            &self.transcript_monitor,
            &self.subagent_monitors,
        ));
    }

    pub(super) fn clear_foreground_wait_state(&mut self, clear_autonomous_turn: bool) {
        self.foreground_bg_wait = false;
        if clear_autonomous_turn {
            self.autonomous_turn_id = None;
            self.autonomous_wakeup_source = None;
        }
        self.autonomous_waiting_summary = None;
        self.last_foreground_wait_summary = None;
        self.last_acp_update_at = None;
        self.transcript_monitor.reset_foreground_settle_state();
    }

    pub(super) async fn begin_frame_boundary(&mut self, frame_seq: Option<u64>) {
        self.core
            .begin_frame_boundary(frame_seq, &self.evt_tx)
            .await;
        self.seg_state.current_frame_seq = self.core.pending_frame_boundary;
    }

    pub(super) async fn drain_superseded_prompts(&mut self, status: AgentMessageDeliveryStatus) {
        while let Some(sup) = self.superseded_prompt_rpcs.pop_front() {
            if let Some(ref tid) = sup.turn_id {
                emit_prompt_delivery(&self.evt_tx, tid, &sup.message_ids, status, None).await;
            }
        }
    }

    pub(super) async fn supersede_active_prompt_for_concurrent_dispatch(&mut self) {
        let prev_tid = self.active_turn_id.take();
        let prev_msg_ids = std::mem::take(&mut self.core.active_turn_message_ids);
        let prev_dispatched = self.last_dispatched_prompt.take();
        if let Some(prev_rpc_key) = self.active_prompt_rpc_key.take() {
            self.superseded_prompt_rpcs.push_back(SupersededAgyPrompt {
                rpc_key: prev_rpc_key,
                turn_id: prev_tid,
                message_ids: prev_msg_ids,
                dispatched_prompt: prev_dispatched,
            });
        } else {
            self.reattached_turn_in_flight = false;
            if let Some(ref tid) = prev_tid {
                emit_prompt_delivery(
                    &self.evt_tx,
                    tid,
                    &prev_msg_ids,
                    AgentMessageDeliveryStatus::Settled,
                    None,
                )
                .await;
            }
        }
    }

    async fn send_session_cancel(&mut self, drop_queued_on_err: bool) -> bool {
        let cancel = json!({
            "jsonrpc": "2.0",
            "method": "session/cancel",
            "params": { "sessionId": self.session_id }
        })
        .to_string();
        if self.shim.write_stdin_line(cancel).await.is_err() {
            if drop_queued_on_err {
                self.core.drop_queued_prompts(&self.evt_tx).await;
            }
            let _ = self.evt_tx.send(DriverEvent::Exited { code: None }).await;
            return false;
        }
        true
    }

    async fn reopen_fresh_session(
        &mut self,
        seed_clean_turns_handoff: bool,
    ) -> Result<String, String> {
        let fresh = open_agy_session(
            &self.cfg,
            &mut self.shim,
            &mut self.next_rpc_id,
            &mut self.core.rpc_registry,
            &mut self.pending_rpcs,
            AgySessionOpenMode::New,
            self.current_base_model.as_deref(),
            self.active_effort,
            &self.mode,
            Some(&mut self.deferred_shim_frames),
        )
        .await?;
        sync_post_open_agy_session_frame_seq(
            &self.cfg,
            &mut self.core.last_seen_frame_seq,
            &mut self.core.pending_frame_boundary,
            fresh.saw_unhandled_frame,
            self.core.pending_attribution_frames.is_empty() && self.deferred_shim_frames.is_empty(),
            &self.evt_tx,
        )
        .await;
        let prev_session_id = std::mem::replace(&mut self.session_id, fresh.session_id);
        self.available_model_ids = fresh.available_model_ids;
        self.canonical_base_ids = fresh.canonical_base_ids;
        self.current_base_model = fresh.current_base_model;
        self.active_effort = fresh.effective_effort;
        self.transcript_monitor = AgyTranscriptMonitor::from_brain_dir_with_session(
            self.agy_data_dir.join("brain").join(&self.session_id),
            &self.session_id,
        );
        self.live_checkpoint_probe =
            AgyLiveCheckpointProbe::new(&self.agy_data_dir, &self.session_id);
        self.transcript_monitor.sync_silent();
        self.transcript_monitor.discard_historical_usage();
        self.replay_filter.clear_all();
        self.wakeup_tools.clear_replay_generation();
        self.refresh_brain_watch_targets();
        let _ = self
            .evt_tx
            .send(DriverEvent::SessionInitialized {
                persistence_ref: self.session_id.clone(),
                model: self.current_base_model.clone(),
            })
            .await;
        if seed_clean_turns_handoff
            && self.session_id != prev_session_id
            && let Some(clean_ctx) = format_agy_clean_turns_handoff(&self.committed_turns)
        {
            self.pending_handoff_context = Some(clean_ctx);
            self.inject_handoff_on_next_prompt = true;
        }
        Ok(prev_session_id)
    }

    pub(super) async fn promote_uncertain_turn(
        &mut self,
        u: UncertainPromptDispatch,
        frame_seq: Option<u64>,
        emit_usage_on_autonomous_end: bool,
        set_current_user_prompt: bool,
        begin_wakeup_tools: bool,
        resolve_rpc_from_registry: bool,
    ) -> String {
        let turn_id = u.turn_id.clone();
        self.core.seen_prompt_ids.record(u.message_id.as_deref());
        if self.autonomous_turn_id.take().is_some() {
            self.transcript_monitor.sync_silent();
            if emit_usage_on_autonomous_end {
                self.transcript_monitor
                    .emit_pending_usage(&self.evt_tx)
                    .await;
            }
        }
        self.autonomous_waiting_summary = None;
        self.transcript_monitor.clear_wakeup_idle_settled();
        self.transcript_monitor.clear_committed_planner_texts();
        self.transcript_monitor.reset_foreground_settle_state();
        self.replay_filter.begin_foreground_turn();
        self.cancelling_active_turn = false;
        self.turn_was_cancelled = false;
        self.cancel_deadline = None;
        self.active_turn_id = Some(turn_id.clone());
        let resolved_rpc_key = if resolve_rpc_from_registry {
            u.rpc_key
                .or_else(|| self.core.rpc_registry.prompt_rpc_for_turn(&turn_id))
        } else {
            u.rpc_key
        };
        self.reattached_turn_in_flight = resolved_rpc_key.is_none();
        self.active_prompt_rpc_key = resolved_rpc_key;
        self.core.active_turn_message_ids = u.message_ids.clone();
        if set_current_user_prompt {
            self.current_turn_user_prompt = Some(u.prompt.clone());
        }
        self.last_dispatched_prompt = Some(QueuedDriverPrompt {
            turn_id: turn_id.clone(),
            prompt: u.prompt,
            message_ids: u.message_ids,
            message_id: u.message_id.clone(),
        });
        self.seg_state = AgyStreamSegmentState {
            turn_tag: turn_id.clone(),
            current_frame_seq: frame_seq,
            ..AgyStreamSegmentState::default()
        };
        self.last_ask_question_raw = None;
        if begin_wakeup_tools {
            self.wakeup_tools.begin_turn();
        }
        emit_turn_running_dispatched(
            &self.evt_tx,
            &turn_id,
            u.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
        turn_id
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn dispatch_prompt_inner(
        &mut self,
        turn_id: String,
        prompt: String,
        shim_idempotency_key: Option<String>,
        emit_turn_activated_message_id: Option<Option<String>>,
        delivery_receipt: Option<&PromptDeliveryReceipt>,
        reused_rpc_id: Option<i64>,
        out_rpc_id: Option<&mut Option<i64>>,
    ) -> Result<(), orbit_shim::ShimError> {
        let (id, key) = self
            .core
            .rpc_registry
            .allocate_or_reuse_prompt_rpc(
                &mut self.next_rpc_id,
                reused_rpc_id,
                &turn_id,
                "session/prompt",
            )
            .await
            .map_err(|e| orbit_shim::ShimError::Io(std::io::Error::other(e)))?;
        if let Some(slot) = out_rpc_id {
            *slot = Some(id);
        }
        let prompt_blocks = build_acp_prompt_blocks_async(
            prompt,
            self.cfg.attachments_dir.clone(),
            self.prompt_media_caps,
        )
        .await;
        let req = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/prompt",
            "params": {
                "sessionId": self.session_id,
                "prompt": prompt_blocks
            }
        })
        .to_string();
        if let Err(err) = crate::driver::write_prompt_to_shim(
            &self.shim,
            req,
            shim_idempotency_key.clone(),
            Some(turn_id.clone()),
        )
        .await
        {
            if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                self.core
                    .rpc_registry
                    .rollback_prompt_rpc(&turn_id, &key)
                    .await;
            }
            return Err(err);
        }
        if self.autonomous_turn_id.take().is_some() {
            self.transcript_monitor.sync_silent();
        }
        self.autonomous_waiting_summary = None;
        self.transcript_monitor.clear_wakeup_idle_settled();
        self.transcript_monitor.clear_committed_planner_texts();
        self.transcript_monitor.reset_foreground_settle_state();
        self.replay_filter.begin_foreground_turn();
        self.active_turn_id = Some(turn_id.clone());
        self.active_prompt_rpc_key = Some(key);
        self.seg_state = AgyStreamSegmentState {
            turn_tag: turn_id.clone(),
            ..AgyStreamSegmentState::default()
        };
        self.last_ask_question_raw = None;
        if let Some(receipt) = delivery_receipt {
            receipt
                .acknowledge_on(shim_idempotency_key, &self.evt_tx, &turn_id)
                .await;
        } else if let Some(msg_id_opt) = emit_turn_activated_message_id {
            emit_turn_activated(&self.evt_tx, &turn_id, msg_id_opt).await;
        }
        let _ = self
            .evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Running { turn_id }))
            .await;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn dispatch_prompt_with_opts(
        &mut self,
        queued: QueuedDriverPrompt,
        shim_idempotency_key: Option<String>,
        emit_turn_activated_message_id: Option<Option<String>>,
        delivery_receipt: Option<&PromptDeliveryReceipt>,
        reused_rpc_id: Option<i64>,
        opts: AgyPromptDispatchOpts,
    ) -> Result<(), ()> {
        let with_handoff = if opts.apply_session_handoff && self.inject_handoff_on_next_prompt {
            self.inject_handoff_on_next_prompt = false;
            prepend_handoff_context(self.pending_handoff_context.take(), &queued.prompt)
        } else {
            queued.prompt
        };
        let effective_prompt = if opts.apply_interrupted_handoff {
            prepend_interrupted_reply_handoff(
                self.pending_interrupted_reply_handoff.take(),
                &with_handoff,
            )
        } else {
            with_handoff
        };
        let mut attempted_rpc_id: Option<i64> = None;
        let orig_message_id = queued.message_id.clone();
        self.core.active_turn_message_ids = queued.message_ids.clone();
        self.last_dispatched_prompt = Some(QueuedDriverPrompt {
            turn_id: queued.turn_id.clone(),
            prompt: effective_prompt.clone(),
            message_ids: queued.message_ids,
            message_id: orig_message_id.clone(),
        });
        if opts.begin_wakeup_tools {
            self.wakeup_tools.begin_turn();
        }
        if let Err(err) = self
            .dispatch_prompt_inner(
                queued.turn_id.clone(),
                effective_prompt.clone(),
                shim_idempotency_key.clone(),
                emit_turn_activated_message_id,
                delivery_receipt,
                reused_rpc_id,
                Some(&mut attempted_rpc_id),
            )
            .await
        {
            let dropped = std::mem::take(&mut self.core.active_turn_message_ids);
            self.last_dispatched_prompt = None;
            let is_timeout = matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_));
            let is_closed = matches!(err, orbit_shim::ShimError::ChannelClosed);
            if is_timeout && opts.record_uncertain_on_timeout {
                record_uncertain_queued_dispatch(
                    &mut self.core.uncertain_prompts,
                    queued.turn_id.clone(),
                    shim_idempotency_key,
                    effective_prompt,
                    dropped.clone(),
                    attempted_rpc_id,
                );
            }
            if let Some(receipt) = delivery_receipt {
                crate::driver::reject_prompt_receipt_for_shim_err(receipt, &err);
            }
            if is_timeout {
                return Ok(());
            }
            if opts.fatal_on_any_err || is_closed {
                emit_prompt_delivery(
                    &self.evt_tx,
                    &queued.turn_id,
                    &dropped,
                    AgentMessageDeliveryStatus::Dropped,
                    None,
                )
                .await;
                if opts.drop_superseded_on_closed {
                    self.concurrently_dispatched_rpc_keys.clear();
                    self.busy_retry_counts.clear();
                    self.drain_superseded_prompts(AgentMessageDeliveryStatus::Dropped)
                        .await;
                }
                if opts.fatal_on_any_err || opts.drop_queued_on_closed {
                    self.core.drop_queued_prompts(&self.evt_tx).await;
                }
                if opts.emit_exited_on_fatal {
                    let _ = self.evt_tx.send(DriverEvent::Exited { code: None }).await;
                }
                return Err(());
            }
            if delivery_receipt.is_none() {
                emit_prompt_delivery(
                    &self.evt_tx,
                    &queued.turn_id,
                    &dropped,
                    AgentMessageDeliveryStatus::Dropped,
                    None,
                )
                .await;
            }
            return Ok(());
        }
        if opts.record_concurrent_key
            && let Some(ref new_rpc_key) = self.active_prompt_rpc_key
        {
            self.concurrently_dispatched_rpc_keys
                .insert(new_rpc_key.clone());
        }
        if opts.record_seen_prompt_id {
            self.core.seen_prompt_ids.record(orig_message_id.as_deref());
        }
        emit_prompt_delivery(
            &self.evt_tx,
            &queued.turn_id,
            &self.core.active_turn_message_ids,
            AgentMessageDeliveryStatus::Dispatched,
            None,
        )
        .await;
        Ok(())
    }

    pub(super) async fn dispatch_queued_prompt(
        &mut self,
        next_q: QueuedDriverPrompt,
        apply_session_handoff: bool,
        emit_exited_on_fatal: bool,
        record_uncertain_on_timeout: bool,
    ) -> Result<(), ()> {
        let (drain_shim_key, emit_activated_msg) =
            derive_queued_drain_shim_key(&next_q, &self.busy_retry_counts);
        self.dispatch_prompt_with_opts(
            next_q,
            drain_shim_key,
            emit_activated_msg,
            None,
            None,
            AgyPromptDispatchOpts {
                apply_session_handoff,
                apply_interrupted_handoff: true,
                begin_wakeup_tools: true,
                record_concurrent_key: false,
                record_seen_prompt_id: false,
                drop_superseded_on_closed: false,
                emit_exited_on_fatal,
                fatal_on_any_err: true,
                drop_queued_on_closed: true,
                record_uncertain_on_timeout,
            },
        )
        .await
    }

    fn take_reused_rpc_id(&mut self, message_id: Option<&str>) -> Option<i64> {
        message_id
            .and_then(|mid| self.core.uncertain_prompts.take_by_message_id(mid))
            .and_then(|u| u.rpc_u64)
            .and_then(|n| i64::try_from(n).ok())
    }

    fn restore_suspended_turn_fields(
        &mut self,
        mut suspended: SuspendedAgyLiveTurn,
        fallback_message_ids: Option<Vec<String>>,
        update_frame_seq: bool,
    ) -> String {
        if update_frame_seq {
            suspended.seg_state.current_frame_seq = self.core.pending_frame_boundary;
        }
        let tid = suspended.turn_id.clone();
        self.reattached_turn_in_flight = suspended.reattached_turn_in_flight;
        self.active_prompt_rpc_key = suspended.active_prompt_rpc_key;
        self.active_turn_id = Some(suspended.turn_id);
        self.core.active_turn_message_ids = if !suspended.message_ids.is_empty() {
            suspended.message_ids
        } else {
            fallback_message_ids.unwrap_or_default()
        };
        self.seg_state = suspended.seg_state;
        tid
    }

    fn init_reattach_seg_state(&mut self, turn_id: &str, hydrate_segments: bool) {
        self.seg_state = AgyStreamSegmentState {
            turn_tag: turn_id.to_string(),
            step_seq: self
                .core
                .historical_turn_steps
                .get(turn_id)
                .copied()
                .unwrap_or(0),
            current_frame_seq: self.core.pending_frame_boundary,
            ..AgyStreamSegmentState::default()
        };
        if hydrate_segments {
            hydrate_agy_turn_open_segments(
                &mut self.seg_state,
                turn_id,
                self.reattach_boot_seq,
                &mut self.core.historical_open_segments,
            );
        }
        self.last_ask_question_raw = None;
        self.wakeup_tools.begin_turn();
    }

    async fn activate_reattach_turn(
        &mut self,
        already: QueuedDriverPrompt,
        historical_recovery: bool,
        finalize_previous: bool,
        hydrate_segments: bool,
    ) {
        if historical_recovery {
            if !self.core.active_turn_is_historical_recovery
                && let Some(live_tid) = self.active_turn_id.take()
            {
                self.suspended_live_turn = Some(SuspendedAgyLiveTurn {
                    turn_id: live_tid,
                    message_ids: std::mem::take(&mut self.core.active_turn_message_ids),
                    reattached_turn_in_flight: self.reattached_turn_in_flight,
                    active_prompt_rpc_key: self.active_prompt_rpc_key.take(),
                    seg_state: std::mem::take(&mut self.seg_state),
                });
            } else {
                if let Some(prev_tid) = self.active_turn_id.as_ref() {
                    self.core
                        .historical_turn_steps
                        .insert(prev_tid.clone(), self.seg_state.step_seq);
                }
                finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
            }
            self.reset_session_on_cancel = false;
            self.reattached_turn_in_flight = true;
            self.core.active_turn_is_historical_recovery = true;
            self.active_turn_id = Some(already.turn_id.clone());
            self.active_prompt_rpc_key =
                self.core.rpc_registry.prompt_rpc_for_turn(&already.turn_id);
            self.core.active_turn_message_ids = already.message_ids;
            self.init_reattach_seg_state(&already.turn_id, true);
            emit_turn_activated(&self.evt_tx, &already.turn_id, already.message_id).await;
            return;
        }
        if finalize_previous {
            if self.core.active_turn_is_historical_recovery {
                if let Some(prev_tid) = self.active_turn_id.as_ref() {
                    self.core
                        .historical_turn_steps
                        .insert(prev_tid.clone(), self.seg_state.step_seq);
                }
                finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
            } else if self.active_turn_id.as_deref() != Some(already.turn_id.as_str()) {
                finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
            }
        }
        self.reset_session_on_cancel = false;
        self.core.active_turn_is_historical_recovery = false;
        if self
            .suspended_live_turn
            .as_ref()
            .is_some_and(|s| s.turn_id == already.turn_id)
            && let Some(suspended) = self.suspended_live_turn.take()
        {
            self.restore_suspended_turn_fields(suspended, Some(already.message_ids), true);
        } else {
            self.reattached_turn_in_flight = true;
            self.active_turn_id = Some(already.turn_id.clone());
            self.active_prompt_rpc_key =
                self.core.rpc_registry.prompt_rpc_for_turn(&already.turn_id);
            self.core.active_turn_message_ids = already.message_ids;
            self.init_reattach_seg_state(&already.turn_id, hydrate_segments);
        }
        emit_turn_running_dispatched(
            &self.evt_tx,
            &already.turn_id,
            already.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
    }

    async fn handle_runtime_settings(
        &mut self,
        new_mode: Option<SessionMode>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
        ack: Option<ControlCommandReceipt>,
    ) {
        if !ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
            return;
        }
        let mut planned: Vec<PlannedControlStep<AgySettingEffect>> = Vec::new();
        let mut local_only_mode: Option<SessionMode> = None;

        if let Some(md) = new_mode {
            let needs_native_mode_rpc = !matches!(md, SessionMode::FullAccess)
                || matches!(self.mode, SessionMode::Plan | SessionMode::AcceptEdits);
            if needs_native_mode_rpc {
                let mode_str = match md {
                    SessionMode::AcceptEdits => "accept-edits",
                    SessionMode::Plan => "plan",
                    SessionMode::Auto | SessionMode::FullAccess => "default",
                    _ => "default",
                };
                let tv = serde_json::to_string(&md).unwrap_or_else(|_| "\"default\"".to_string());
                let payload = json!({
                    "jsonrpc": "2.0",
                    "method": "session/set_mode",
                    "params": { "sessionId": self.session_id, "modeId": mode_str }
                })
                .to_string();
                planned.push(PlannedControlStep {
                    method: "session/set_mode".to_string(),
                    target_field: "mode",
                    target_value: tv,
                    payload_template: payload,
                    effect: AgySettingEffect::Mode(md),
                });
            } else {
                local_only_mode = Some(md);
            }
        }

        let model_or_effort_changed = model.is_some() || effort.is_some();
        let mut next_effort = self.active_effort;
        let mut next_base_model = self.current_base_model.clone();
        let mut local_only_model_effort = false;
        if let Some(ref m) = model {
            let inferred = if effort.is_none() && !self.canonical_base_ids.contains(m) {
                strip_trailing_effort_suffix(m).1
            } else {
                None
            };
            if let Some(inf) = inferred {
                next_effort = Some(inf);
            }
            let norm = normalize_agy_base_model_id(m, &self.canonical_base_ids);
            if effort.is_none() && agy_model_lacks_effort(&norm, &self.available_model_ids) {
                next_effort = None;
            }
            next_base_model = Some(norm);
        }
        if effort.is_some() {
            next_effort = effort;
        }
        if model_or_effort_changed {
            if let Some(ref base_m) = next_base_model {
                let mut template_id = 0i64;
                let reqs = build_agy_model_config_requests(
                    &self.session_id,
                    base_m,
                    next_effort,
                    &self.available_model_ids,
                    &self.canonical_base_ids,
                    &mut template_id,
                );
                if reqs.is_empty() {
                    local_only_model_effort = true;
                } else {
                    for (_, payload) in reqs {
                        let method_name = payload
                            .get("method")
                            .and_then(|v| v.as_str())
                            .unwrap_or("session/set_config_option")
                            .to_string();
                        let params = payload.get("params").cloned().unwrap_or_else(|| json!({}));
                        let req_model = (method_name == "session/set_model")
                            .then(|| model.clone())
                            .flatten();
                        let req_effort = if method_name == "session/set_config_option" {
                            effort.or(next_effort)
                        } else if model.is_some() {
                            effort
                        } else {
                            None
                        };
                        let (tf, tv) = if let Some(ref rm) = req_model {
                            ("model", rm.clone())
                        } else if let Some(re) = req_effort {
                            ("effort", serde_json::to_string(&re).unwrap_or_default())
                        } else {
                            ("", String::new())
                        };
                        let tmpl = json!({
                            "jsonrpc": "2.0",
                            "method": &method_name,
                            "params": params,
                        })
                        .to_string();
                        planned.push(PlannedControlStep {
                            method: method_name,
                            target_field: tf,
                            target_value: tv,
                            payload_template: tmpl,
                            effect: AgySettingEffect::ModelConfig {
                                requested_model: req_model,
                                requested_effort: req_effort,
                                next_base_model: next_base_model.clone(),
                                next_effort,
                            },
                        });
                    }
                }
            } else {
                local_only_model_effort = true;
            }
        }

        if let Some(enabled) = fast_mode
            && enabled != self.cfg.fast_mode
        {
            let fast_params = build_agy_set_fast_mode_request(0, &self.session_id, enabled)
                .get("params")
                .cloned()
                .unwrap_or_else(|| json!({}));
            let tmpl = json!({
                "jsonrpc": "2.0",
                "method": "session/set_config_option",
                "params": fast_params,
            })
            .to_string();
            planned.push(PlannedControlStep {
                method: "session/set_config_option".to_string(),
                target_field: "fast_mode",
                target_value: if enabled { "true" } else { "false" }.to_string(),
                payload_template: tmpl,
                effect: AgySettingEffect::FastMode(enabled),
            });
        }

        let mode = &mut self.mode;
        let current_base_model = &mut self.current_base_model;
        let active_effort = &mut self.active_effort;
        let cfg_fast_mode = &mut self.cfg.fast_mode;
        let pending_fast_mode_rpcs = &mut self.pending_fast_mode_rpcs;
        let apply_local = submit_planned_control_batch(
            "Antigravity",
            ControlOpWireKind::JsonRpc,
            &self.shim,
            &self.evt_tx,
            &mut self.next_rpc_id,
            &mut self.core.rpc_registry,
            &mut self.pending_control_batches,
            planned,
            ack,
            local_only_mode.clone(),
            local_only_model_effort,
            true,
            |key, effect| match effect {
                AgySettingEffect::Mode(md) => *mode = md,
                AgySettingEffect::ModelConfig {
                    requested_model,
                    requested_effort,
                    next_base_model: nb,
                    next_effort: ne,
                } => {
                    if requested_model.is_some() {
                        *current_base_model = nb;
                    }
                    if requested_effort.is_some() {
                        *active_effort = ne;
                    }
                }
                AgySettingEffect::FastMode(enabled) => {
                    *cfg_fast_mode = enabled;
                    pending_fast_mode_rpcs.insert(key.to_string(), enabled);
                }
            },
        )
        .await;
        if apply_local {
            if let Some(md) = local_only_mode {
                self.mode = md;
            }
            if model_or_effort_changed {
                self.current_base_model = next_base_model;
                self.active_effort = next_effort;
            }
        }
    }

    async fn handle_command(&mut self, cmd: DriverCommand) -> bool {
        match cmd {
            DriverCommand::SendPrompt {
                turn_id,
                prompt,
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
                self.user_interrupted = false;
                self.pending_self_heal = None;
                self.consecutive_self_heals = 0;
                let is_in_active_wakeup = self.is_active_wakeup();
                let has_active_rpc_turn =
                    self.active_prompt_rpc_key.is_some() || self.active_turn_id.is_some();
                if !has_active_rpc_turn
                    && self.core.uncertain_prompts.has_new_turn()
                    && !self
                        .core
                        .uncertain_prompts
                        .contains_message_id(message_id.as_deref())
                {
                    let blocking_tid = match self.core.resolve_pre_send_uncertain(&self.shim).await
                    {
                        UncertainPreSendResolution::Clear => None,
                        UncertainPreSendResolution::PromoteDeliveredAndQueue(u) => Some(
                            self.promote_uncertain_turn(
                                u,
                                self.seg_state.current_frame_seq,
                                true,
                                false,
                                false,
                                false,
                            )
                            .await,
                        ),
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
                let has_pending_gates =
                    !self.pending_perms.is_empty() || !self.pending_elicits.is_empty();
                if has_active_rpc_turn || is_in_active_wakeup || has_pending_gates {
                    let effective_behavior = if origin == PromptOrigin::Agent
                        && matches!(behavior, ActiveTurnBehavior::Steer)
                    {
                        ActiveTurnBehavior::Queue
                    } else {
                        behavior
                    };
                    let can_dispatch_during_fg_bg_wait = self.foreground_bg_wait
                        && has_active_rpc_turn
                        && !is_in_active_wakeup
                        && !has_pending_gates
                        && !self.cancelling_active_turn;
                    let blocking_tid = self.active_turn_id.clone().or_else(|| {
                        is_in_active_wakeup
                            .then(|| self.autonomous_turn_id.clone())
                            .flatten()
                    });
                    if matches!(effective_behavior, ActiveTurnBehavior::Queue)
                        && !can_dispatch_during_fg_bg_wait
                    {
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
                                blocking_tid,
                                delivery_receipt.as_ref(),
                                true,
                            )
                            .await;
                        return true;
                    } else if matches!(effective_behavior, ActiveTurnBehavior::Interrupt) {
                        self.cancel_pending_perms_and_elicits().await;
                        flush_replay_buffers_to_stream(
                            &mut self.replay_filter,
                            &mut self.seg_state,
                            &self.evt_tx,
                        )
                        .await;
                        self.replay_filter.clear_all();
                        self.wakeup_tools.clear_replay_generation();
                        if !self.foreground_bg_wait
                            && let Some(partial) = snapshot_active_partial_reply(&self.seg_state)
                        {
                            self.pending_cancelled_partial_reply = Some(partial);
                        }
                        self.clear_foreground_wait_state(true);
                        finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
                        settle_cancelled_turn_resources(
                            &mut self.bg_tracker,
                            &mut self.wakeup_tools,
                            &mut self.subagent_monitors,
                            &self.evt_tx,
                        )
                        .await;
                        self.concurrently_dispatched_rpc_keys.clear();
                        self.busy_retry_counts.clear();
                        self.drain_superseded_prompts(AgentMessageDeliveryStatus::Settled)
                            .await;
                        if has_active_rpc_turn {
                            if let Some(ref receipt) = delivery_receipt {
                                receipt.acknowledge_deferred_in_queue(
                                    message_id.clone(),
                                    DeferredPromptPriority::InterruptReplacement,
                                );
                            }
                            self.core.seen_prompt_ids.record(message_id.as_deref());
                            self.turn_was_cancelled = true;
                            self.cancelling_active_turn = true;
                            self.cancel_deadline =
                                Some(tokio::time::Instant::now() + Duration::from_secs(10));
                            let cancel = json!({
                                "jsonrpc": "2.0",
                                "method": "session/cancel",
                                "params": { "sessionId": self.session_id }
                            })
                            .to_string();
                            if self.shim.write_stdin_line(cancel).await.is_err() {
                                self.core.drop_queued_prompts(&self.evt_tx).await;
                                emit_prompt_delivery(
                                    &self.evt_tx,
                                    &turn_id,
                                    &message_ids,
                                    AgentMessageDeliveryStatus::Dropped,
                                    None,
                                )
                                .await;
                                let _ = self.evt_tx.send(DriverEvent::Exited { code: None }).await;
                                return false;
                            }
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
                                    blocking_tid,
                                    None,
                                    false,
                                )
                                .await;
                            return true;
                        }
                        if is_in_active_wakeup {
                            let cancel = json!({
                                "jsonrpc": "2.0",
                                "method": "session/cancel",
                                "params": { "sessionId": self.session_id }
                            })
                            .to_string();
                            if self.shim.write_stdin_line(cancel).await.is_err() {
                                if let Some(ref receipt) = delivery_receipt {
                                    receipt.acknowledge_without_activating(message_id.clone());
                                }
                                self.core.drop_queued_prompts(&self.evt_tx).await;
                                emit_prompt_delivery(
                                    &self.evt_tx,
                                    &turn_id,
                                    &message_ids,
                                    AgentMessageDeliveryStatus::Dropped,
                                    None,
                                )
                                .await;
                                let _ = self.evt_tx.send(DriverEvent::Exited { code: None }).await;
                                return false;
                            }
                        }
                        self.autonomous_turn_id = None;
                        self.autonomous_wakeup_source = None;
                        self.transcript_monitor.sync_silent();
                        self.transcript_monitor
                            .emit_pending_usage(&self.evt_tx)
                            .await;
                    } else if has_pending_gates {
                        let priority = if origin == PromptOrigin::Human {
                            DeferredPromptPriority::HumanSteer
                        } else {
                            DeferredPromptPriority::Queue
                        };
                        self.core
                            .enqueue_prompt(
                                &self.evt_tx,
                                priority,
                                QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id,
                                },
                                blocking_tid,
                                delivery_receipt.as_ref(),
                                true,
                            )
                            .await;
                        return true;
                    } else if self.cancelling_active_turn {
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
                                blocking_tid,
                                delivery_receipt.as_ref(),
                                true,
                            )
                            .await;
                        return true;
                    } else if has_active_rpc_turn {
                        let bg_deltas = self.transcript_monitor.poll_foreground_bg_deltas();
                        self.transcript_monitor
                            .emit_live_context_telemetry(
                                self.current_base_model.as_deref(),
                                &self.evt_tx,
                            )
                            .await;
                        let prev_sub_len = self.subagent_monitors.len();
                        if !bg_deltas.is_empty() {
                            apply_foreground_bg_deltas(
                                &self.cfg.agent_id,
                                bg_deltas,
                                &mut self.wakeup_tools,
                                &mut self.bg_tracker,
                                &mut self.core.tool_cache,
                                &mut self.subagent_monitors,
                                &self.evt_tx,
                            )
                            .await;
                        }
                        if self.subagent_monitors.len() != prev_sub_len {
                            self.refresh_brain_watch_targets();
                        }
                        flush_replay_buffers_to_stream(
                            &mut self.replay_filter,
                            &mut self.seg_state,
                            &self.evt_tx,
                        )
                        .await;
                        self.replay_filter.clear_all();
                        self.wakeup_tools.clear_replay_generation();
                        self.clear_foreground_wait_state(true);
                        finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
                        self.supersede_active_prompt_for_concurrent_dispatch().await;
                        let reused_rpc_id = self.take_reused_rpc_id(message_id.as_deref());
                        return self
                            .dispatch_prompt_with_opts(
                                QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id: message_id.clone(),
                                },
                                message_id,
                                None,
                                delivery_receipt.as_ref(),
                                reused_rpc_id,
                                AgyPromptDispatchOpts {
                                    apply_session_handoff: true,
                                    apply_interrupted_handoff: true,
                                    begin_wakeup_tools: false,
                                    record_concurrent_key: true,
                                    record_seen_prompt_id: true,
                                    drop_superseded_on_closed: true,
                                    emit_exited_on_fatal: true,
                                    fatal_on_any_err: false,
                                    drop_queued_on_closed: true,
                                    record_uncertain_on_timeout: true,
                                },
                            )
                            .await
                            .is_ok();
                    } else {
                        let prev_sub_len = self.subagent_monitors.len();
                        self.flush_wakeup_steps_before_steer().await;
                        if self.subagent_monitors.len() != prev_sub_len {
                            self.refresh_brain_watch_targets();
                        }
                        self.clear_foreground_wait_state(false);
                        finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
                        let reused_rpc_id = self.take_reused_rpc_id(message_id.as_deref());
                        return self
                            .dispatch_prompt_with_opts(
                                QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id: message_id.clone(),
                                },
                                message_id,
                                None,
                                delivery_receipt.as_ref(),
                                reused_rpc_id,
                                AgyPromptDispatchOpts {
                                    apply_session_handoff: true,
                                    apply_interrupted_handoff: true,
                                    begin_wakeup_tools: false,
                                    record_concurrent_key: true,
                                    record_seen_prompt_id: true,
                                    drop_superseded_on_closed: false,
                                    emit_exited_on_fatal: true,
                                    fatal_on_any_err: false,
                                    drop_queued_on_closed: true,
                                    record_uncertain_on_timeout: true,
                                },
                            )
                            .await
                            .is_ok();
                    }
                }

                self.clear_foreground_wait_state(false);
                self.cancelling_active_turn = false;
                self.turn_was_cancelled = false;
                self.reset_session_on_cancel = false;
                self.cancel_deadline = None;
                let raw_prompt_for_history = prompt.clone();
                if self.autonomous_turn_id.take().is_some() {
                    self.autonomous_wakeup_source = None;
                    let bg_deltas = self.transcript_monitor.sync_silent_with_bg_tasks();
                    self.transcript_monitor
                        .emit_pending_usage(&self.evt_tx)
                        .await;
                    if !bg_deltas.is_empty() {
                        apply_foreground_bg_deltas(
                            &self.cfg.agent_id,
                            bg_deltas,
                            &mut self.wakeup_tools,
                            &mut self.bg_tracker,
                            &mut self.core.tool_cache,
                            &mut self.subagent_monitors,
                            &self.evt_tx,
                        )
                        .await;
                    }
                }
                let reused_rpc_id = self.take_reused_rpc_id(message_id.as_deref());
                self.current_turn_user_prompt = Some(raw_prompt_for_history);
                return self
                    .dispatch_prompt_with_opts(
                        QueuedDriverPrompt {
                            turn_id,
                            prompt,
                            message_ids,
                            message_id: message_id.clone(),
                        },
                        message_id,
                        None,
                        delivery_receipt.as_ref(),
                        reused_rpc_id,
                        AgyPromptDispatchOpts {
                            apply_session_handoff: true,
                            apply_interrupted_handoff: true,
                            begin_wakeup_tools: true,
                            record_concurrent_key: false,
                            record_seen_prompt_id: true,
                            drop_superseded_on_closed: false,
                            emit_exited_on_fatal: false,
                            fatal_on_any_err: false,
                            drop_queued_on_closed: true,
                            record_uncertain_on_timeout: true,
                        },
                    )
                    .await
                    .is_ok();
            }
            DriverCommand::Interrupt => {
                self.user_interrupted = true;
                self.core.uncertain_prompts.clear();
                self.pending_self_heal = None;
                self.core.drop_queued_prompts(&self.evt_tx).await;
                self.drain_superseded_prompts(AgentMessageDeliveryStatus::Settled)
                    .await;
                flush_replay_buffers_to_stream(
                    &mut self.replay_filter,
                    &mut self.seg_state,
                    &self.evt_tx,
                )
                .await;
                self.replay_filter.clear_all();
                self.wakeup_tools.clear_replay_generation();
                self.reset_session_on_cancel = false;
                if !self.foreground_bg_wait
                    && let Some(partial) = snapshot_active_partial_reply(&self.seg_state)
                {
                    self.pending_cancelled_partial_reply = Some(partial);
                }
                self.clear_foreground_wait_state(false);
                finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
                let had_active_rpc =
                    self.active_prompt_rpc_key.is_some() || self.active_turn_id.is_some();
                let had_active_wakeup = self.is_active_wakeup();
                self.cancelling_active_turn = had_active_rpc;
                if had_active_rpc {
                    self.turn_was_cancelled = true;
                    self.cancel_deadline =
                        Some(tokio::time::Instant::now() + Duration::from_secs(10));
                }
                settle_cancelled_turn_resources(
                    &mut self.bg_tracker,
                    &mut self.wakeup_tools,
                    &mut self.subagent_monitors,
                    &self.evt_tx,
                )
                .await;
                if self.autonomous_turn_id.take().is_some() || had_active_wakeup {
                    self.autonomous_wakeup_source = None;
                    self.autonomous_waiting_summary = None;
                    self.transcript_monitor.sync_silent();
                    if !had_active_rpc {
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                            .await;
                    }
                }
                self.cancel_pending_perms_and_elicits().await;
                if !self.send_session_cancel(false).await {
                    return false;
                }
            }
            DriverCommand::InterruptAndDrainQueue => {
                self.user_interrupted = false;
                self.pending_self_heal = None;
                self.drain_superseded_prompts(AgentMessageDeliveryStatus::Settled)
                    .await;
                flush_replay_buffers_to_stream(
                    &mut self.replay_filter,
                    &mut self.seg_state,
                    &self.evt_tx,
                )
                .await;
                self.replay_filter.clear_all();
                self.wakeup_tools.clear_replay_generation();
                self.reset_session_on_cancel = false;
                if !self.foreground_bg_wait
                    && let Some(partial) = snapshot_active_partial_reply(&self.seg_state)
                {
                    self.pending_cancelled_partial_reply = Some(partial);
                }
                let had_active_rpc =
                    self.active_prompt_rpc_key.is_some() || self.active_turn_id.is_some();
                let had_active_wakeup = self.is_active_wakeup();
                let had_autonomous_turn = self.autonomous_turn_id.take().is_some();
                self.clear_foreground_wait_state(true);
                finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
                self.cancel_pending_perms_and_elicits().await;
                settle_cancelled_turn_resources(
                    &mut self.bg_tracker,
                    &mut self.wakeup_tools,
                    &mut self.subagent_monitors,
                    &self.evt_tx,
                )
                .await;
                if had_active_rpc {
                    self.turn_was_cancelled = true;
                    self.cancelling_active_turn = true;
                    self.cancel_deadline =
                        Some(tokio::time::Instant::now() + Duration::from_secs(10));
                    if !self.send_session_cancel(true).await {
                        return false;
                    }
                } else {
                    if had_active_wakeup {
                        if !self.send_session_cancel(true).await {
                            return false;
                        }
                        self.transcript_monitor.sync_silent();
                    }
                    if !self.core.uncertain_prompts.has_new_turn()
                        && let Some(next) = self.core.pop_next_queued_prompt()
                    {
                        if self
                            .dispatch_queued_prompt(next, true, false, true)
                            .await
                            .is_err()
                        {
                            return false;
                        }
                    } else if had_autonomous_turn || had_active_wakeup {
                        self.transcript_monitor.sync_silent();
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                            .await;
                    }
                }
            }
            DriverCommand::SetMode {
                mode: new_mode,
                ack,
            } => {
                self.handle_runtime_settings(Some(new_mode), None, None, None, ack)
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
                mode: new_mode,
                model,
                effort,
                fast_mode,
                ack,
            } => {
                self.handle_runtime_settings(new_mode, model, effort, fast_mode, ack)
                    .await;
            }
            DriverCommand::ResolvePermission {
                request_id,
                decision,
                delivery_receipt,
            } => {
                if let Some(p) = self.pending_perms.remove(&request_id) {
                    let outcome = p.perm_options.outcome_for_decision(decision.as_str());
                    let resp = json!({
                        "jsonrpc": "2.0",
                        "id": p.rpc_id,
                        "result": { "outcome": outcome }
                    })
                    .to_string();
                    let require_ack = delivery_receipt.is_some();
                    if let Err(err) = crate::driver::write_permission_response_to_shim(
                        &self.shim,
                        &request_id,
                        decision.as_str(),
                        resp,
                        require_ack,
                    )
                    .await
                    {
                        self.pending_perms.insert(request_id.clone(), p);
                        if let Some(receipt) = delivery_receipt {
                            receipt.confirm_err(format!(
                                "failed to write Antigravity permission response to child stdin: {err}"
                            ));
                        }
                    } else {
                        let rpc_id_json =
                            serde_json::to_string(&p.rpc_id).unwrap_or_else(|_| "null".to_string());
                        self.core
                            .resolved_perms
                            .record(rpc_id_json, p.source_shim_seq, request_id);
                        if let Some(receipt) = delivery_receipt {
                            receipt.confirm_ok();
                        }
                        self.emit_post_gate_status().await;
                    }
                } else if let Some(receipt) = delivery_receipt {
                    receipt.confirm_err(format!(
                        "permission request `{request_id}` not found in attached Antigravity driver"
                    ));
                }
            }
            DriverCommand::ResolvePlanApproval {
                request_id,
                action,
                edited_plan_markdown,
                feedback: _,
                target_mode,
                delivery_receipt,
            } => {
                let perm = self.pending_perms.remove(&request_id);
                let has_edits = edited_plan_markdown
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty());
                let compute_outcome = |p: &PendingPerm| -> Value {
                    match action {
                        orbit_protocol::PlanApprovalAction::ApproveAndBuild if !has_edits => {
                            p.perm_options.outcome_for_decision("allow")
                        }
                        _ => p.perm_options.deny_outcome(),
                    }
                };
                if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild) {
                    let mode_str = match target_mode {
                        SessionMode::AcceptEdits => "accept-edits",
                        SessionMode::Plan => "plan",
                        SessionMode::Auto | SessionMode::FullAccess => "default",
                        _ => "default",
                    };
                    let rpc_key = match send_runtime_agy_control_rpc(
                        &self.shim,
                        &mut self.next_rpc_id,
                        &mut self.core.rpc_registry,
                        "session/set_mode",
                        json!({
                            "sessionId": self.session_id,
                            "modeId": mode_str
                        }),
                    )
                    .await
                    {
                        Ok(key) => key,
                        Err(err) => {
                            if let Some(p) = perm {
                                self.pending_perms.insert(request_id, p);
                            }
                            let msg = format!(
                                "Failed to send Antigravity plan-approval session/set_mode: {err}"
                            );
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::Notice {
                                    level: "warning".into(),
                                    message: msg.clone(),
                                })
                                .await;
                            if let Some(r) = delivery_receipt {
                                r.confirm_err(msg);
                            }
                            return true;
                        }
                    };
                    let deferred_perm = perm.map(|p| {
                        let outcome = compute_outcome(&p);
                        (p, outcome)
                    });
                    self.pending_plan_mode_switches.insert(
                        rpc_key,
                        PendingAgyPlanModeSwitch {
                            request_id,
                            target_mode,
                            previous_mode: self.mode.clone(),
                            deferred_perm,
                            delivery_receipt,
                        },
                    );
                    return true;
                }
                if let Some(p) = perm {
                    let outcome = compute_outcome(&p);
                    let resp = json!({
                        "jsonrpc": "2.0",
                        "id": p.rpc_id,
                        "result": { "outcome": outcome }
                    })
                    .to_string();
                    if self.shim.write_stdin_line(resp).await.is_err() {
                        if let Some(r) = delivery_receipt {
                            r.confirm_err(
                                "Antigravity shim stdin closed while sending plan approval",
                            );
                        }
                    } else if let Some(r) = delivery_receipt {
                        r.confirm_ok();
                    }
                    self.emit_post_gate_status().await;
                } else if let Some(r) = delivery_receipt {
                    r.confirm_ok();
                }
            }
            DriverCommand::AnswerQuestion {
                request_id,
                answers,
            } => {
                let mut resolved = false;
                if let Some(p) = self.pending_perms.remove(&request_id)
                    && p.is_question
                {
                    resolved = true;
                    let mut answers_map = serde_json::Map::new();
                    let mut content_map = serde_json::Map::new();
                    for (idx, q) in p.raw_questions.iter().enumerate() {
                        let joined = answers.get(idx).map(|v| v.join(", ")).unwrap_or_default();
                        answers_map.insert(q.question.clone(), Value::String(joined.clone()));
                        content_map.insert(format!("q{idx}"), Value::String(joined));
                    }
                    let resp = json!({
                        "jsonrpc": "2.0",
                        "id": p.rpc_id,
                        "result": {
                            "outcome": {
                                "outcome": "selected",
                                "optionId": p.perm_options.question_option_id(),
                                "updatedInput": { "answers": answers_map }
                            },
                            "updatedInput": { "answers": answers_map },
                            "_meta": {
                                "antigravity": {
                                    "answers": answers_map,
                                    "content": content_map
                                }
                            }
                        }
                    })
                    .to_string();
                    let _ = self.shim.write_stdin_line(resp).await;
                } else if let Some(el) = self.pending_elicits.remove(&request_id) {
                    resolved = true;
                    let content = build_elicitation_response_content(&el.fields, &answers);
                    let resp = json!({
                        "jsonrpc": "2.0",
                        "id": el.rpc_id,
                        "result": {
                            "action": "accept",
                            "content": content
                        }
                    })
                    .to_string();
                    let _ = self.shim.write_stdin_line(resp).await;
                }
                if resolved {
                    self.emit_post_gate_status().await;
                }
            }
            DriverCommand::ConfirmUncertainPrompt {
                turn_id,
                message_id,
                dispatched_after_seq,
                receipt,
            } => {
                let fallback_tid = self.active_turn_id.clone();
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
                        let _ = self
                            .promote_uncertain_turn(
                                dispatch,
                                self.seg_state.current_frame_seq,
                                true,
                                false,
                                false,
                                false,
                            )
                            .await;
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
            self.begin_frame_boundary(frame_seq).await;
        }
        match frame {
            ShimFrame::StdoutLine { line, .. } => self.handle_stdout_line(line, frame_seq).await,
            ShimFrame::StderrLine { line, .. } => {
                let trimmed = line.trim();
                if !trimmed.is_empty() {
                    if let Some((category, notice_msg)) = classify_agy_stderr_notice(trimmed) {
                        warn!(
                            agent_id = %self.cfg.agent_id,
                            session_id = %self.session_id,
                            stderr_category = category,
                            stderr = %trimmed,
                            "Antigravity runtime reported fatal stderr error"
                        );
                        let now = Instant::now();
                        let should_emit =
                            self.last_stderr_notice.get(category).is_none_or(|prev| {
                                now.duration_since(*prev) >= Duration::from_secs(30)
                            });
                        if should_emit {
                            self.last_stderr_notice.insert(category, now);
                            let _ = self
                                .evt_tx
                                .send(DriverEvent::Notice {
                                    level: "error".into(),
                                    message: notice_msg,
                                })
                                .await;
                        }
                    } else {
                        let lower = trimmed.to_ascii_lowercase();
                        if lower.contains("error")
                            || lower.contains("fatal")
                            || lower.contains("panic")
                        {
                            warn!(
                                agent_id = %self.cfg.agent_id,
                                session_id = %self.session_id,
                                stderr = %trimmed,
                                "Antigravity stderr"
                            );
                        } else {
                            tracing::debug!(
                                agent_id = %self.cfg.agent_id,
                                session_id = %self.session_id,
                                stderr = %trimmed,
                                "Antigravity stderr"
                            );
                        }
                    }
                }
                true
            }
            ShimFrame::Exited { code } => {
                crate::driver::fail_control_ops_on_exit(
                    code,
                    &mut self.core.rpc_registry,
                    &mut self.pending_control_batches,
                    &self.core.failed_control_settlements,
                    self.core.pending_frame_boundary,
                )
                .await;
                self.drain_superseded_prompts(AgentMessageDeliveryStatus::Dropped)
                    .await;
                self.core
                    .drop_all_pending_and_active_prompts(
                        self.active_turn_id.as_deref(),
                        &self.evt_tx,
                    )
                    .await;
                if code != Some(0) {
                    warn!(
                        agent_id = %self.cfg.agent_id,
                        session_id = %self.session_id,
                        exit_code = ?code,
                        "Antigravity shim process exited"
                    );
                } else {
                    info!(
                        agent_id = %self.cfg.agent_id,
                        session_id = %self.session_id,
                        exit_code = ?code,
                        "Antigravity shim process exited cleanly"
                    );
                }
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
            && self.active_prompt_rpc_key.is_none()
            && self.core.uncertain_prompts.has_new_turn()
            && let Some(ref val_pre) = parsed_pre
        {
            let has_id_pre = val_pre.get("id").filter(|v| !v.is_null()).is_some();
            let method_pre = val_pre.get("method").and_then(Value::as_str);
            let needs_frame_attr = (!has_id_pre
                && method_pre == Some("session/update")
                && !self.cancelling_active_turn
                && matches!(
                    val_pre
                        .pointer("/params/update/sessionUpdate")
                        .and_then(Value::as_str)
                        .unwrap_or(""),
                    "agent_message_chunk"
                        | "agent_thought_chunk"
                        | "tool_call"
                        | "tool_call_update"
                        | "plan"
                ))
                || (has_id_pre && method_pre == Some("session/request_permission"))
                || (has_id_pre
                    && method_pre.is_none()
                    && (val_pre.pointer("/result/stopReason").is_some()
                        || val_pre.get("error").is_some())
                    && serde_json::from_value::<RpcId>(val_pre["id"].clone())
                        .ok()
                        .is_none_or(|rid| {
                            !self.core.uncertain_prompts.contains_rpc_key(&rid.as_key())
                        }));
            if needs_frame_attr {
                match self
                    .core
                    .resolve_frame_uncertain_prompt(&self.shim, &self.evt_tx, frame_seq, line)
                    .await
                {
                    FrameUncertainStep::Proceed(_) => {}
                    FrameUncertainStep::Promote { dispatch, .. } => {
                        let _ = self
                            .promote_uncertain_turn(dispatch, frame_seq, false, false, false, false)
                            .await;
                    }
                    FrameUncertainStep::DeferredContinue => return true,
                    FrameUncertainStep::FatalExit => return false,
                }
            }
        }
        self.begin_frame_boundary(frame_seq).await;
        if let Some(switched) = self.core.reattach_router.take_turn_for_frame(
            self.core.pending_frame_boundary,
            self.active_turn_id.as_deref(),
        ) {
            self.activate_reattach_turn(switched.prompt, switched.historical_recovery, true, true)
                .await;
        }
        let Some(val) = parsed_pre else {
            return true;
        };
        let has_id = val.get("id").filter(|v| !v.is_null()).is_some();
        let method = val.get("method").and_then(|v| v.as_str());

        if has_id && method.is_none() {
            return self.handle_rpc_response(&val).await;
        } else if !has_id && method == Some("session/update") {
            if let Some(update) = val.pointer("/params/update") {
                self.handle_session_update(update).await;
            }
        } else if has_id && method == Some("session/request_permission") {
            self.last_acp_update_at = Some(Instant::now());
            self.wake_from_foreground_bg_wait(false, true).await;
            let effective_tid = self
                .active_turn_id
                .clone()
                .or_else(|| self.autonomous_turn_id.clone());
            let extra_plan_roots =
                crate::plan_approval::extra_plan_roots_from_session_env(&self.cfg.extra_env);
            handle_acp_permission_request(
                &val,
                &self.mode,
                &self.cfg.cwd,
                self.cfg.attachments_dir.as_deref(),
                &extra_plan_roots,
                &effective_tid,
                self.core.pending_frame_boundary,
                &self.shim,
                &mut self.pending_perms,
                &mut self.pending_gate_order,
                &self.core.resolved_perms,
                &self.evt_tx,
            )
            .await;
        } else if has_id && method == Some("elicitation/create") {
            self.last_acp_update_at = Some(Instant::now());
            self.wake_from_foreground_bg_wait(false, true).await;
            let effective_tid = self
                .active_turn_id
                .clone()
                .or_else(|| self.autonomous_turn_id.clone());
            handle_acp_elicitation_request(
                &val,
                &effective_tid,
                self.last_ask_question_raw.as_deref(),
                &mut self.pending_elicits,
                &mut self.pending_gate_order,
                &self.evt_tx,
            )
            .await;
        }
        true
    }

    async fn handle_rpc_response(&mut self, val: &Value) -> bool {
        let Ok(rid) = serde_json::from_value::<RpcId>(val["id"].clone()) else {
            return true;
        };
        let key = rid.as_key();
        let has_prompt_stop_reason = val.pointer("/result/stopReason").is_some();
        if !has_prompt_stop_reason && let Some(enabled) = self.pending_fast_mode_rpcs.remove(&key) {
            self.core.rpc_registry.remove_control_rpc_local(&key);
            self.core
                .rpc_registry
                .mark_rpc_resolved(&key, self.core.pending_frame_boundary)
                .await;
            if val.get("error").filter(|v| !v.is_null()).is_some() {
                let state_label = if enabled { "on" } else { "off" };
                let _ = self
                    .evt_tx
                    .send(DriverEvent::Notice {
                        level: "info".into(),
                        message: format!(
                            "Fast mode ({state_label}) saved; takes effect on next Antigravity session restart."
                        ),
                    })
                    .await;
            }
            return true;
        }
        if !has_prompt_stop_reason
            && let Some(pending_switch) = self.pending_plan_mode_switches.remove(&key)
        {
            self.core.rpc_registry.remove_control_rpc_local(&key);
            self.core
                .rpc_registry
                .mark_rpc_resolved(&key, self.core.pending_frame_boundary)
                .await;
            if let Some(err_obj) = val.get("error").filter(|v| !v.is_null()) {
                let err_msg = err_obj
                    .get("message")
                    .and_then(|v| v.as_str())
                    .unwrap_or("session/set_mode failed");
                self.mode = pending_switch.previous_mode;
                if let Some((p, _)) = pending_switch.deferred_perm {
                    self.pending_perms.insert(pending_switch.request_id, p);
                }
                let full_err =
                    format!("Failed to switch session mode before approving plan: {err_msg}");
                let _ = self
                    .evt_tx
                    .send(DriverEvent::Notice {
                        level: "error".into(),
                        message: full_err.clone(),
                    })
                    .await;
                if let Some(r) = pending_switch.delivery_receipt {
                    r.confirm_err(full_err);
                }
            } else {
                self.mode = pending_switch.target_mode;
                if let Some((p, outcome)) = pending_switch.deferred_perm {
                    let resp = json!({
                        "jsonrpc": "2.0",
                        "id": p.rpc_id,
                        "result": { "outcome": outcome }
                    })
                    .to_string();
                    if self.shim.write_stdin_line(resp).await.is_err() {
                        drop(pending_switch.delivery_receipt);
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::Notice {
                                level: "error".into(),
                                message: "Antigravity applied the target mode, but shim stdin closed before plan approval response could be written".into(),
                            })
                            .await;
                    } else if let Some(r) = pending_switch.delivery_receipt {
                        r.confirm_ok();
                    }
                    self.emit_post_gate_status().await;
                } else if let Some(r) = pending_switch.delivery_receipt {
                    r.confirm_ok();
                }
            }
            return true;
        }
        if !has_prompt_stop_reason && let Some(batch) = self.pending_control_batches.remove(&key) {
            let response_error = val.get("error").filter(|v| !v.is_null()).map(|err_val| {
                crate::driver::format_jsonrpc_control_error(&batch.current.method, err_val)
            });
            let is_ok = response_error.is_none();
            let mut applied_newest = false;
            let mode = &mut self.mode;
            let current_base_model = &mut self.current_base_model;
            let active_effort = &mut self.active_effort;
            let cfg_fast_mode = &mut self.cfg.fast_mode;
            let res = crate::driver::settle_online_control_batch(
                "Antigravity",
                &self.shim,
                &self.evt_tx,
                &mut self.core.rpc_registry,
                &mut self.pending_control_batches,
                &mut self.core.failed_control_settlements,
                &mut self.core.pending_frame_boundary,
                batch,
                response_error,
                true,
                |effect, applied_to_agent, applied| {
                    if !applied_to_agent {
                        return None;
                    }
                    applied_newest = true;
                    match effect {
                        AgySettingEffect::Mode(md) => {
                            *mode = md.clone();
                            applied.mode = Some(md.clone());
                            Some(md)
                        }
                        AgySettingEffect::ModelConfig {
                            requested_model,
                            requested_effort,
                            next_base_model,
                            next_effort,
                        } => {
                            if let Some(m) = requested_model {
                                *current_base_model = next_base_model;
                                applied.model = Some(m);
                            }
                            if let Some(e) = requested_effort {
                                *active_effort = next_effort;
                                applied.effort = Some(e);
                            }
                            None
                        }
                        AgySettingEffect::FastMode(enabled) => {
                            *cfg_fast_mode = enabled;
                            applied.fast_mode = Some(enabled);
                            None
                        }
                    }
                },
            )
            .await;
            if let Some((Some(md), _)) = res.completed_local_only {
                self.mode = md;
            }
            if is_ok
                && res.settled_ok
                && applied_newest
                && let Some(opts) = val
                    .pointer("/result/configOptions")
                    .and_then(|v| v.as_array())
            {
                sync_agy_config_options(
                    opts,
                    &mut self.canonical_base_ids,
                    &mut self.current_base_model,
                    &mut self.active_effort,
                );
            }
            return true;
        }
        if !has_prompt_stop_reason && self.core.rpc_registry.has_control_rpc(&key) {
            let response_error = val
                .get("error")
                .filter(|v| !v.is_null())
                .map(|err_val| crate::driver::format_jsonrpc_control_error("control_rpc", err_val));
            let is_ok = response_error.is_none();
            let can_resume_now = self.core.can_resume_control_now();
            let mut applied_newest = false;
            let canonical_base_ids = &self.canonical_base_ids;
            let mode = &mut self.mode;
            let current_base_model = &mut self.current_base_model;
            let active_effort = &mut self.active_effort;
            let cfg_fast_mode = &mut self.cfg.fast_mode;
            let settled_ok = crate::driver::settle_detached_control_rpc(
                &self.shim,
                &self.evt_tx,
                &mut self.core.rpc_registry,
                &mut self.core.failed_control_settlements,
                &mut self.core.pending_frame_boundary,
                can_resume_now,
                &key,
                response_error,
                |tf, tv| {
                    applied_newest = true;
                    apply_agy_settled_control_field(
                        tf,
                        tv,
                        canonical_base_ids,
                        mode,
                        current_base_model,
                        active_effort,
                        cfg_fast_mode,
                    )
                },
            )
            .await;
            if is_ok
                && settled_ok
                && applied_newest
                && let Some(opts) = val
                    .pointer("/result/configOptions")
                    .and_then(|v| v.as_array())
            {
                sync_agy_config_options(
                    opts,
                    &mut self.canonical_base_ids,
                    &mut self.current_base_model,
                    &mut self.active_effort,
                );
            }
            return true;
        }
        if let Some(pos) = self
            .superseded_prompt_rpcs
            .iter()
            .position(|sup| sup.rpc_key == key)
        {
            self.concurrently_dispatched_rpc_keys.remove(&key);
            self.core
                .rpc_registry
                .mark_rpc_resolved(&key, self.core.pending_frame_boundary)
                .await;
            if let Some(sup) = self.superseded_prompt_rpcs.remove(pos)
                && let Some(ref tid) = sup.turn_id
                && !sup.message_ids.is_empty()
            {
                emit_prompt_delivery(
                    &self.evt_tx,
                    tid,
                    &sup.message_ids,
                    AgentMessageDeliveryStatus::Settled,
                    None,
                )
                .await;
            }
            return true;
        }
        if self.active_prompt_rpc_key.is_none()
            && self.active_turn_id.is_none()
            && let Some(u) = self.core.uncertain_prompts.take_by_rpc_key(&key)
        {
            let _ = self
                .promote_uncertain_turn(
                    u,
                    self.core.pending_frame_boundary,
                    true,
                    false,
                    false,
                    true,
                )
                .await;
        }
        let is_target_prompt_completion = (self.active_prompt_rpc_key.is_some()
            || self.reattached_turn_in_flight)
            && matches!(
                self.core.rpc_registry.classify_response(
                    val,
                    &key,
                    self.active_prompt_rpc_key.as_deref(),
                ),
                crate::driver::AcpRpcResponseMatch::TargetPromptCompletion
            );
        if is_target_prompt_completion {
            return self.handle_prompt_completion_response(val, &key).await;
        }
        true
    }

    async fn handle_prompt_completion_response(&mut self, val: &Value, key: &str) -> bool {
        let was_concurrent_dispatch = self.concurrently_dispatched_rpc_keys.remove(key);
        self.core
            .rpc_registry
            .mark_rpc_resolved(key, self.core.pending_frame_boundary)
            .await;
        let stop_reason = val.pointer("/result/stopReason").and_then(|v| v.as_str());
        let was_cancelled = self.cancelling_active_turn
            || self.turn_was_cancelled
            || stop_reason == Some("cancelled");
        if !was_cancelled && let Some(err_obj) = val.get("error").filter(|v| !v.is_null()) {
            let err_msg = err_obj
                .get("message")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let is_busy_err = is_agy_session_busy_error(err_msg);
            if !is_agy_missing_trajectory_error(err_msg)
                && (was_concurrent_dispatch
                    || !self.superseded_prompt_rpcs.is_empty()
                    || is_busy_err)
                && let Some(rejected) = self.last_dispatched_prompt.take()
            {
                let rejected_turn_id = rejected.turn_id.clone();
                let rejected_msg_ids = std::mem::take(&mut self.core.active_turn_message_ids);
                let retry_attempt = {
                    let count = self
                        .busy_retry_counts
                        .entry(rejected_turn_id.clone())
                        .or_insert(0);
                    *count = count.saturating_add(1);
                    *count
                };
                if let Some(prev) = self.superseded_prompt_rpcs.pop_back() {
                    self.active_prompt_rpc_key = Some(prev.rpc_key);
                    self.active_turn_id = prev.turn_id.clone();
                    self.core.active_turn_message_ids = prev.message_ids;
                    self.last_dispatched_prompt = prev.dispatched_prompt;
                    if let Some(ref restored_tid) = self.active_turn_id {
                        self.seg_state.turn_tag = restored_tid.clone();
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Running {
                                turn_id: restored_tid.clone(),
                            }))
                            .await;
                    }
                    emit_prompt_delivery(
                        &self.evt_tx,
                        &rejected_turn_id,
                        &rejected_msg_ids,
                        AgentMessageDeliveryStatus::Queued,
                        self.active_turn_id.clone(),
                    )
                    .await;
                    self.core.pending_human_steers.push_front(rejected);
                    return true;
                }
                self.reattached_turn_in_flight = false;
                self.cancelling_active_turn = false;
                self.turn_was_cancelled = false;
                self.cancel_deadline = None;
                self.active_prompt_rpc_key = None;
                self.active_turn_id = None;
                self.clear_foreground_wait_state(true);
                if retry_attempt > MAX_CONCURRENT_BUSY_RETRIES {
                    self.busy_retry_counts.remove(&rejected_turn_id);
                    emit_prompt_delivery(
                        &self.evt_tx,
                        &rejected_turn_id,
                        &rejected_msg_ids,
                        AgentMessageDeliveryStatus::Queued,
                        None,
                    )
                    .await;
                    self.core.pending_human_steers.push_front(rejected);
                    let msg = if err_msg.is_empty() {
                        "Antigravity session remained busy across retries".to_string()
                    } else {
                        err_msg.to_string()
                    };
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                            message: msg,
                            recoverable: true,
                        }))
                        .await;
                    return true;
                }
                emit_prompt_delivery(
                    &self.evt_tx,
                    &rejected_turn_id,
                    &rejected_msg_ids,
                    AgentMessageDeliveryStatus::Queued,
                    None,
                )
                .await;
                let base_key = rejected
                    .message_id
                    .as_deref()
                    .or_else(|| rejected.message_ids.first().map(String::as_str));
                let retry_shim_key = derive_busy_retry_shim_key(base_key, retry_attempt);
                return self
                    .dispatch_prompt_with_opts(
                        rejected,
                        retry_shim_key,
                        None,
                        None,
                        None,
                        AgyPromptDispatchOpts {
                            apply_session_handoff: false,
                            apply_interrupted_handoff: false,
                            begin_wakeup_tools: true,
                            record_concurrent_key: false,
                            record_seen_prompt_id: false,
                            drop_superseded_on_closed: false,
                            emit_exited_on_fatal: true,
                            fatal_on_any_err: false,
                            drop_queued_on_closed: true,
                            record_uncertain_on_timeout: true,
                        },
                    )
                    .await
                    .is_ok();
            }
        }
        let reconcile_in_place_only =
            was_cancelled || self.core.pending_interrupt_replacement.is_some();
        self.reattached_turn_in_flight = false;
        self.cancelling_active_turn = false;
        self.turn_was_cancelled = false;
        self.cancel_deadline = None;
        self.active_prompt_rpc_key = None;
        self.clear_foreground_wait_state(true);
        if !self.core.active_turn_is_historical_recovery {
            self.pending_perms.clear();
            self.pending_plan_mode_switches.clear();
            self.pending_elicits.clear();
            self.pending_gate_order.clear();
        } else if let Some(ref tid) = self.active_turn_id {
            self.core
                .historical_turn_steps
                .insert(tid.clone(), self.seg_state.step_seq);
        }
        self.last_ask_question_raw = None;
        flush_replay_buffers_to_stream(&mut self.replay_filter, &mut self.seg_state, &self.evt_tx)
            .await;
        self.replay_filter.clear_all();
        self.wakeup_tools.clear_replay_generation();
        finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
        let finished_turn_id = self.active_turn_id.take();

        if let Some(err_obj) = val.get("error") {
            let err_msg = err_obj
                .get("message")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if !self.recovered_missing_trajectory
                && is_agy_missing_trajectory_error(err_msg)
                && let Some(failed_q) = self.last_dispatched_prompt.take()
            {
                self.recovered_missing_trajectory = true;
                let old_short: String = self.session_id.chars().take(8).collect();
                warn!(
                    agent_id = %self.cfg.agent_id,
                    old_session_id = %self.session_id,
                    error = %err_msg,
                    "Antigravity trajectory missing on disk; transparently recreating session with conversation handoff"
                );
                match self.reopen_fresh_session(false).await {
                    Ok(_) => {
                        let _ = self
                            .evt_tx
                            .send(DriverEvent::Notice {
                                level: "info".into(),
                                message: format!(
                                    "Previous Antigravity session ({old_short}…) was evicted from local cache; automatically started a fresh session with recent conversation context restored."
                                ),
                            })
                            .await;
                        let recovered_prompt = prepend_handoff_context(
                            self.pending_handoff_context.take(),
                            &failed_q.prompt,
                        );
                        self.last_dispatched_prompt = Some(QueuedDriverPrompt {
                            turn_id: failed_q.turn_id.clone(),
                            prompt: recovered_prompt.clone(),
                            message_ids: failed_q.message_ids,
                            message_id: failed_q.message_id,
                        });
                        self.wakeup_tools.begin_turn();
                        if self
                            .dispatch_prompt_inner(
                                failed_q.turn_id.clone(),
                                recovered_prompt,
                                None,
                                None,
                                None,
                                None,
                                None,
                            )
                            .await
                            .is_err()
                        {
                            let dropped = std::mem::take(&mut self.core.active_turn_message_ids);
                            emit_prompt_delivery(
                                &self.evt_tx,
                                &failed_q.turn_id,
                                &dropped,
                                AgentMessageDeliveryStatus::Dropped,
                                None,
                            )
                            .await;
                            self.core.drop_queued_prompts(&self.evt_tx).await;
                            return false;
                        }
                        return true;
                    }
                    Err(reopen_err) => {
                        warn!(
                            agent_id = %self.cfg.agent_id,
                            error = %reopen_err,
                            "Failed to create fresh Antigravity session after missing trajectory"
                        );
                    }
                }
            }
        }
        self.last_dispatched_prompt = None;
        let settled_msg_ids = std::mem::take(&mut self.core.active_turn_message_ids);
        let is_unexecuted_busy_error = val
            .get("error")
            .and_then(|e| e.get("message"))
            .and_then(|m| m.as_str())
            .is_some_and(is_agy_session_busy_error);
        if let Some(ref tid) = finished_turn_id {
            self.busy_retry_counts.remove(tid);
            if !is_unexecuted_busy_error {
                emit_prompt_delivery(
                    &self.evt_tx,
                    tid,
                    &settled_msg_ids,
                    AgentMessageDeliveryStatus::Settled,
                    None,
                )
                .await;
            }
        }

        let (bg_deltas, committed_texts) = self.transcript_monitor.sync_silent_for_turn_end();
        self.transcript_monitor
            .emit_live_context_telemetry(self.current_base_model.as_deref(), &self.evt_tx)
            .await;
        if !is_unexecuted_busy_error {
            self.transcript_monitor
                .emit_pending_usage(&self.evt_tx)
                .await;
        }
        let finished_user_prompt = self.current_turn_user_prompt.take();
        let should_reset_session = std::mem::take(&mut self.reset_session_on_cancel);
        if !was_cancelled && val.get("error").is_none() {
            if let Some(u_txt) = finished_user_prompt {
                let a_txt = committed_texts
                    .last()
                    .cloned()
                    .or_else(|| self.seg_state.latest_msg_text.clone())
                    .unwrap_or_default();
                self.committed_turns.push((u_txt, a_txt));
                if self.committed_turns.len() > 8 {
                    self.committed_turns.remove(0);
                }
            }
        } else if was_cancelled
            && should_reset_session
            && self.pending_cancelled_partial_reply.is_none()
            && committed_texts.is_empty()
        {
            let _ = self.reopen_fresh_session(true).await;
        }
        if was_cancelled
            && let Some(partial) = self.pending_cancelled_partial_reply.take()
            && self.transcript_monitor.active_path().is_some()
            && !planner_texts_committed_reply(&committed_texts, &partial)
        {
            self.pending_interrupted_reply_handoff =
                Some(format_interrupted_reply_handoff(&partial));
            if self.core.pending_interrupt_replacement.is_none() {
                let _ = self
                    .evt_tx
                    .send(DriverEvent::Notice {
                        level: "info".into(),
                        message: "Interrupted before completion; partial reply context will be carried into your next turn.".into(),
                    })
                    .await;
            }
        } else {
            self.pending_cancelled_partial_reply = None;
        }
        apply_foreground_bg_deltas_with_mode(
            &self.cfg.agent_id,
            bg_deltas,
            reconcile_in_place_only,
            was_cancelled,
            false,
            &mut self.wakeup_tools,
            &mut self.bg_tracker,
            &mut self.core.tool_cache,
            &mut self.subagent_monitors,
            &self.evt_tx,
        )
        .await;
        if !was_cancelled {
            self.materialize_due_unbound_bg_tasks_self(true, reconcile_in_place_only)
                .await;
        }
        if was_cancelled {
            settle_cancelled_turn_resources(
                &mut self.bg_tracker,
                &mut self.wakeup_tools,
                &mut self.subagent_monitors,
                &self.evt_tx,
            )
            .await;
        } else {
            let active_bg_calls = self.bg_tracker.active_call_ids();
            let settle_status = if val.get("error").is_some() {
                ToolCallStatus::Failed
            } else {
                ToolCallStatus::Completed
            };
            if reconcile_in_place_only {
                let settlements: Vec<(String, ToolCallStatus)> = self
                    .wakeup_tools
                    .settle_open_tools(&active_bg_calls)
                    .into_iter()
                    .map(|(cid, _, _)| {
                        self.core.tool_cache.complete(&cid);
                        (cid, settle_status)
                    })
                    .collect();
                if !settlements.is_empty() {
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::ReconcileBackgroundTasks(settlements))
                        .await;
                }
            } else {
                for (cid, detail, bg_info) in self.wakeup_tools.settle_open_tools(&active_bg_calls)
                {
                    self.core.tool_cache.complete(&cid);
                    let _ = self
                        .evt_tx
                        .send(DriverEvent::ToolCall {
                            call_id: cid,
                            status: settle_status,
                            detail,
                            background_task: bg_info,
                        })
                        .await;
                }
            }
        }

        let was_historical_recovery =
            std::mem::take(&mut self.core.active_turn_is_historical_recovery);
        let replay_still_pending = self.core.is_replay_still_pending(was_historical_recovery);
        if let Some(already) = self
            .core
            .reattach_router
            .pop_ready_on_turn_end(self.core.pending_frame_boundary)
        {
            self.activate_reattach_turn(already, false, false, true)
                .await;
        } else if was_historical_recovery
            && !self.core.reattach_router.has_pending_turns()
            && let Some(suspended) = self.suspended_live_turn.take()
        {
            self.reset_session_on_cancel = false;
            let tid = self.restore_suspended_turn_fields(suspended, None, true);
            emit_turn_activated(&self.evt_tx, &tid, None).await;
        } else if !replay_still_pending
            && !self.core.uncertain_prompts.has_new_turn()
            && let Some(next_q) = self.core.pop_next_queued_prompt()
        {
            self.reset_session_on_cancel = false;
            self.current_turn_user_prompt = Some(next_q.prompt.clone());
            if self
                .dispatch_queued_prompt(next_q, true, false, true)
                .await
                .is_err()
            {
                return false;
            }
        } else if was_historical_recovery {
            // R19-01: Historical recovery finished; keep live status.
        } else if let Some(err_obj) = val.get("error") {
            let msg = err_obj
                .get("message")
                .and_then(|v| v.as_str())
                .unwrap_or("Antigravity turn failed")
                .to_string();
            warn!(
                agent_id = %self.cfg.agent_id,
                session_id = %self.session_id,
                error = %msg,
                "Antigravity ACP session/prompt failed"
            );
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                    message: msg,
                    recoverable: true,
                }))
                .await;
        } else if !self.user_interrupted
            && !was_cancelled
            && !self.active_waiting_summary().is_empty()
        {
            let wait_tid = format!("bgwait_{}", uuid::Uuid::new_v4().simple());
            let waiting_on = self.active_waiting_summary();
            self.autonomous_turn_id = Some(wait_tid.clone());
            self.autonomous_waiting_summary = Some(waiting_on);
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Waiting {
                    turn_id: Some(wait_tid),
                    waiting_on,
                }))
                .await;
        } else {
            self.autonomous_waiting_summary = None;
            let _ = self
                .evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                .await;
        }
        true
    }

    async fn handle_session_update(&mut self, update: &Value) {
        let update_kind = update
            .get("sessionUpdate")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if update_kind == "config_option_update"
            && let Some(opts) = update.get("configOptions").and_then(|v| v.as_array())
        {
            sync_agy_config_options(
                opts,
                &mut self.canonical_base_ids,
                &mut self.current_base_model,
                &mut self.active_effort,
            );
        }
        let in_post_turn_wakeup =
            self.active_turn_id.is_none() && self.autonomous_turn_id.is_some();
        if !self.cancelling_active_turn && !in_post_turn_wakeup && self.active_turn_id.is_some() {
            if is_foreground_activity_acp_update(update_kind) {
                self.last_acp_update_at = Some(Instant::now());
                self.wake_from_foreground_bg_wait(true, true).await;
            } else if !self.foreground_bg_wait && update_kind == "tool_call_update" {
                self.last_acp_update_at = Some(Instant::now());
            }
        }
        let is_idle_session = self.active_turn_id.is_none() && self.autonomous_turn_id.is_none();
        if !self.cancelling_active_turn
            && !in_post_turn_wakeup
            && !is_idle_session
            && update_kind == "agent_message_chunk"
            && self.seg_state.active_msg_id.is_none()
        {
            let bg_deltas = self
                .transcript_monitor
                .poll_foreground_bg_deltas_async()
                .await;
            self.transcript_monitor
                .emit_live_context_telemetry(self.current_base_model.as_deref(), &self.evt_tx)
                .await;
            let prev_sub_len = self.subagent_monitors.len();
            if !bg_deltas.is_empty() {
                apply_foreground_bg_deltas(
                    &self.cfg.agent_id,
                    bg_deltas,
                    &mut self.wakeup_tools,
                    &mut self.bg_tracker,
                    &mut self.core.tool_cache,
                    &mut self.subagent_monitors,
                    &self.evt_tx,
                )
                .await;
            }
            self.materialize_due_unbound_bg_tasks_self(true, false)
                .await;
            if self.subagent_monitors.len() != prev_sub_len {
                self.refresh_brain_watch_targets();
            }
        }
        let allow_update = should_allow_acp_session_update(
            self.cancelling_active_turn,
            self.active_turn_id.is_some(),
            self.autonomous_turn_id.is_some(),
            update_kind,
        );
        let prev_sub_len = self.subagent_monitors.len();
        if allow_update
            && let Some(sig_cancel) = handle_acp_session_update(
                &self.cfg.agent_id,
                &self.session_id,
                update,
                in_post_turn_wakeup,
                &mut self.wakeup_tools,
                &mut self.replay_filter,
                &mut self.bg_tracker,
                &mut self.seg_state,
                &mut self.core.tool_cache,
                &mut self.subagent_monitors,
                &mut self.last_ask_question_raw,
                &self.evt_tx,
            )
            .await
            && !self.user_interrupted
            && self.pending_self_heal.is_none()
        {
            self.pending_self_heal = Some(PendingSelfHeal {
                task_id: sig_cancel.task_id,
                reason: sig_cancel.reason,
                log_path: sig_cancel.log_path,
                output_tail: sig_cancel.output_tail,
                detected_at: Instant::now(),
                transcript_step_at_detect: self.transcript_monitor.max_seen_step(),
            });
        }
        if self.subagent_monitors.len() != prev_sub_len {
            self.refresh_brain_watch_targets();
        }
    }

    async fn handle_cancel_deadline(&mut self) -> bool {
        self.cancel_deadline = None;
        self.cancelling_active_turn = false;
        self.turn_was_cancelled = false;
        self.reattached_turn_in_flight = false;
        self.active_prompt_rpc_key = None;
        self.clear_foreground_wait_state(true);
        let timed_out_tid = self.active_turn_id.take();
        self.core
            .emit_settled_active_turn(timed_out_tid.as_deref(), &self.evt_tx)
            .await;
        self.pending_perms.clear();
        self.pending_plan_mode_switches.clear();
        self.pending_elicits.clear();
        self.pending_gate_order.clear();
        self.last_ask_question_raw = None;
        flush_replay_buffers_to_stream(&mut self.replay_filter, &mut self.seg_state, &self.evt_tx)
            .await;
        self.replay_filter.clear_all();
        self.wakeup_tools.clear_replay_generation();
        finalize_agy_stream_segments(&mut self.seg_state, &self.evt_tx).await;
        let (bg_deltas, committed_texts) = self.transcript_monitor.sync_silent_for_turn_end();
        self.transcript_monitor
            .emit_live_context_telemetry(self.current_base_model.as_deref(), &self.evt_tx)
            .await;
        self.transcript_monitor
            .emit_pending_usage(&self.evt_tx)
            .await;
        self.current_turn_user_prompt = None;
        let timed_out_partial = self.pending_cancelled_partial_reply.take();
        let should_reset_on_timeout =
            std::mem::take(&mut self.reset_session_on_cancel) || timed_out_partial.is_none();
        if let Some(partial) = timed_out_partial
            && self.transcript_monitor.active_path().is_some()
            && !planner_texts_committed_reply(&committed_texts, &partial)
        {
            self.pending_interrupted_reply_handoff =
                Some(format_interrupted_reply_handoff(&partial));
        } else if should_reset_on_timeout {
            let _ = self.reopen_fresh_session(true).await;
        }
        apply_foreground_bg_deltas_with_mode(
            &self.cfg.agent_id,
            bg_deltas,
            true,
            true,
            false,
            &mut self.wakeup_tools,
            &mut self.bg_tracker,
            &mut self.core.tool_cache,
            &mut self.subagent_monitors,
            &self.evt_tx,
        )
        .await;
        settle_cancelled_turn_resources(
            &mut self.bg_tracker,
            &mut self.wakeup_tools,
            &mut self.subagent_monitors,
            &self.evt_tx,
        )
        .await;
        let _ = self
            .evt_tx
            .send(DriverEvent::Notice {
                level: "warning".into(),
                message: "Antigravity cancel timed out waiting for turn settlement; resetting active turn state.".into(),
            })
            .await;
        self.drain_superseded_prompts(AgentMessageDeliveryStatus::Settled)
            .await;
        if !self.core.uncertain_prompts.has_new_turn()
            && let Some(next_q) = self.core.pop_next_queued_prompt()
        {
            return self
                .dispatch_queued_prompt(next_q, false, false, true)
                .await
                .is_ok();
        }
        let _ = self
            .evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
        true
    }
}

#[cfg(test)]
pub(super) async fn run_agy_actor(
    cfg: SessionLaunchConfig,
    shim: orbit_shim::ShimClient,
    is_reattached: bool,
    cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    Box::pin(run_agy_actor_with_readiness(
        cfg,
        shim,
        is_reattached,
        cmd_rx,
        evt_tx,
        None,
    ))
    .await;
}

pub(super) async fn run_agy_actor_with_readiness(
    cfg: SessionLaunchConfig,
    mut shim: orbit_shim::ShimClient,
    is_reattached: bool,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
    ready_tx: Option<tokio::sync::watch::Sender<crate::driver::DriverReadiness>>,
) {
    let mut rpc_registry = SessionRpcRegistry::from_session_config(&cfg, &shim, is_reattached);
    let mut next_rpc_id: i64 = rpc_registry.initial_next_rpc_id(is_reattached, 100_000, 1);
    let mut pending_rpcs: HashMap<String, oneshot::Sender<Result<Value, Value>>> = HashMap::new();
    let mut inject_handoff_on_next_prompt = false;
    let mut prompt_media_caps = AcpPromptMediaCaps::antigravity();
    let mut recovered_missing_trajectory = false;
    let mut deferred_shim_frames: VecDeque<ShimFrame> = VecDeque::new();

    let (session_id, available_model_ids, canonical_base_ids, active_effort, current_base_model) =
        if is_reattached && let Some(ref sid) = cfg.resume_session_id {
            (
                sid.clone(),
                HashSet::new(),
                HashSet::new(),
                cfg.effort,
                cfg.model.clone(),
            )
        } else {
            let init_rx = match send_acp_req(
                &shim,
                &mut next_rpc_id,
                &mut rpc_registry,
                &mut pending_rpcs,
                "initialize",
                json!({
                    "protocolVersion": 1,
                    "clientCapabilities": { "elicitation": { "form": {} } },
                    "clientInfo": { "name": "orbit", "version": env!("CARGO_PKG_VERSION") }
                }),
            )
            .await
            {
                Ok(rx) => rx,
                Err(err) => {
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                            message: format!("Antigravity ACP initialize failed: {err}"),
                            recoverable: false,
                        }))
                        .await;
                    if !is_reattached {
                        let _ = shim.kill().await;
                    }
                    return;
                }
            };
            let init_val = match wait_rpc_during_boot(
                &mut shim,
                &mut rpc_registry,
                &mut pending_rpcs,
                init_rx,
                &cfg.shim_seq_tracker,
            )
            .await
            {
                Ok(v) => v,
                Err(_) => {
                    warn!(agent_id = %cfg.agent_id, "Antigravity ACP initialize failed");
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                            message: "Antigravity ACP initialize failed".into(),
                            recoverable: false,
                        }))
                        .await;
                    if !is_reattached {
                        let _ = shim.kill().await;
                    }
                    return;
                }
            };
            prompt_media_caps = AcpPromptMediaCaps::from_antigravity_initialize(&init_val);

            let opened = if let Some(ref fork_sid) = cfg.fork_from_session_id {
                let native_attempt = if agy_supports_session_fork(&init_val) {
                    open_agy_session(
                        &cfg,
                        &mut shim,
                        &mut next_rpc_id,
                        &mut rpc_registry,
                        &mut pending_rpcs,
                        AgySessionOpenMode::Fork(fork_sid),
                        cfg.model.as_deref(),
                        cfg.effort,
                        &cfg.mode,
                        None,
                    )
                    .await
                } else {
                    Err("session/fork not advertised by Antigravity ACP".to_string())
                };
                match native_attempt {
                    Ok(s)
                        if !s.session_id.is_empty()
                            && s.session_id != "unknown"
                            && s.session_id != *fork_sid =>
                    {
                        s
                    }
                    other => {
                        let reason = match other {
                            Err(e) => e,
                            Ok(s) => format!(
                                "session/fork returned non-distinct or empty sessionId `{}`",
                                s.session_id
                            ),
                        };
                        warn!(
                            agent_id = %cfg.agent_id,
                            source_session_id = %fork_sid,
                            reason = %reason,
                            native_fork_only = cfg.native_fork_only,
                            "Antigravity native session/fork unavailable; falling back"
                        );
                        if cfg.native_fork_only {
                            let _ = shim.kill().await;
                            return;
                        }
                        match open_agy_session(
                            &cfg,
                            &mut shim,
                            &mut next_rpc_id,
                            &mut rpc_registry,
                            &mut pending_rpcs,
                            AgySessionOpenMode::New,
                            cfg.model.as_deref(),
                            cfg.effort,
                            &cfg.mode,
                            Some(&mut deferred_shim_frames),
                        )
                        .await
                        {
                            Ok(fresh) => {
                                inject_handoff_on_next_prompt = true;
                                fresh
                            }
                            Err(e) => {
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                        message: format!(
                                            "Antigravity fork fresh session open failed: {e}"
                                        ),
                                        recoverable: false,
                                    }))
                                    .await;
                                if !is_reattached {
                                    let _ = shim.kill().await;
                                }
                                return;
                            }
                        }
                    }
                }
            } else {
                let open_mode = match cfg.resume_session_id.as_deref() {
                    Some(sid) => AgySessionOpenMode::Load(sid),
                    None => AgySessionOpenMode::New,
                };
                let boot_deferred = matches!(open_mode, AgySessionOpenMode::New)
                    .then_some(&mut deferred_shim_frames);
                match open_agy_session(
                    &cfg,
                    &mut shim,
                    &mut next_rpc_id,
                    &mut rpc_registry,
                    &mut pending_rpcs,
                    open_mode,
                    cfg.model.as_deref(),
                    cfg.effort,
                    &cfg.mode,
                    boot_deferred,
                )
                .await
                {
                    Ok(s) => {
                        if cfg.resume_session_id.is_none() && cfg.fallback_handoff_context.is_some()
                        {
                            inject_handoff_on_next_prompt = true;
                        }
                        s
                    }
                    Err(first_err)
                        if cfg.resume_session_id.is_some()
                            && is_agy_missing_trajectory_error(&first_err) =>
                    {
                        let old_short: String = cfg
                            .resume_session_id
                            .as_deref()
                            .unwrap_or_default()
                            .chars()
                            .take(8)
                            .collect();
                        warn!(
                            agent_id = %cfg.agent_id,
                            old_session_id = ?cfg.resume_session_id,
                            error = %first_err,
                            "Antigravity session/load failed with missing trajectory; transparently creating fresh session"
                        );
                        match open_agy_session(
                            &cfg,
                            &mut shim,
                            &mut next_rpc_id,
                            &mut rpc_registry,
                            &mut pending_rpcs,
                            AgySessionOpenMode::New,
                            cfg.model.as_deref(),
                            cfg.effort,
                            &cfg.mode,
                            Some(&mut deferred_shim_frames),
                        )
                        .await
                        {
                            Ok(fresh) => {
                                inject_handoff_on_next_prompt = true;
                                recovered_missing_trajectory = true;
                                let _ = evt_tx
                                .send(DriverEvent::Notice {
                                    level: "info".into(),
                                    message: format!(
                                        "Previous Antigravity session ({old_short}…) was evicted from local cache; automatically started a fresh session with recent conversation context restored."
                                    ),
                                })
                                .await;
                                fresh
                            }
                            Err(e) => {
                                let _ = evt_tx
                                .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                    message: format!(
                                        "Antigravity session open failed: {first_err} (fresh session fallback: {e})"
                                    ),
                                    recoverable: false,
                                }))
                                .await;
                                if !is_reattached {
                                    let _ = shim.kill().await;
                                }
                                return;
                            }
                        }
                    }
                    Err(e) => {
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                message: format!("Antigravity session open failed: {e}"),
                                recoverable: false,
                            }))
                            .await;
                        if !is_reattached {
                            let _ = shim.kill().await;
                        }
                        return;
                    }
                }
            };
            (
                opened.session_id,
                opened.available_model_ids,
                opened.canonical_base_ids,
                opened.effective_effort.or(cfg.effort),
                opened.current_base_model,
            )
        };

    let _ = evt_tx
        .send(DriverEvent::SessionInitialized {
            persistence_ref: session_id.clone(),
            model: if is_reattached {
                None
            } else {
                current_base_model.clone()
            },
        })
        .await;

    let active_turn_id = is_reattached
        .then(|| cfg.persisted_active_turn_id.clone())
        .flatten();
    let reattached_turn_in_flight = is_reattached
        && (active_turn_id.is_some() || !cfg.persisted_open_assistant_segments.is_empty());
    let active_prompt_rpc_key = if is_reattached {
        active_turn_id
            .as_deref()
            .and_then(|tid| rpc_registry.prompt_rpc_for_turn(tid))
    } else {
        None
    };
    let mut seg_state = if let Some(ref tid) = active_turn_id {
        AgyStreamSegmentState {
            turn_tag: tid.clone(),
            step_seq: cfg.persisted_turn_step_seq,
            ..AgyStreamSegmentState::default()
        }
    } else {
        AgyStreamSegmentState::default()
    };
    let reattach_boot_seq = cfg.shim_after_seq.unwrap_or(0);
    if is_reattached {
        let implicit_prefix = active_turn_id
            .as_deref()
            .map(|tid| format!("agy_msg_{tid}_"));
        for (mid, text) in &cfg.persisted_open_assistant_segments {
            if !mid.is_empty() {
                let prov = cfg
                    .persisted_reattach_state
                    .open_segment_provenance
                    .get(mid);
                let is_ambig = prov.is_some_and(|p| p.ambiguous_ring_evicted_legacy);
                let first_seq = prov.map(|p| p.effective_first_seq()).unwrap_or(0);
                if first_seq > reattach_boot_seq {
                    if !is_ambig {
                        seg_state
                            .deferred_open_segments
                            .insert(mid.clone(), text.clone());
                    }
                    continue;
                }
                if !is_ambig {
                    if !seg_state.msg_accum.contains_key(mid) {
                        seg_state.msg_order.push(mid.clone());
                    }
                    seg_state.msg_accum.insert(mid.clone(), text.clone());
                    seg_state.latest_msg_text = Some(text.clone());
                }
                if implicit_prefix
                    .as_deref()
                    .is_none_or(|pfx| mid.starts_with(pfx))
                {
                    seg_state.active_msg_id = Some(mid.clone());
                }
            }
        }
        seg_state.reattach_guard = crate::driver::ReattachSegmentGuard::new(
            &cfg.persisted_reattach_state.open_segment_provenance,
        );
    }

    let mut tool_cache: ToolCallCache<ToolCallDetail> = ToolCallCache::default();
    let mut subagent_monitors: HashMap<String, AgySubagentMonitorEntry> = HashMap::new();
    let agy_data_dir = resolve_agy_data_dir_with_extra_env(&cfg.extra_env);
    let mut transcript_monitor = AgyTranscriptMonitor::from_brain_dir_with_session(
        agy_data_dir.join("brain").join(&session_id),
        &session_id,
    );
    let historical_bg_deltas = transcript_monitor.sync_silent_with_bg_tasks();
    transcript_monitor.clear_committed_planner_texts();
    transcript_monitor.discard_historical_usage();
    transcript_monitor
        .emit_live_context_telemetry(current_base_model.as_deref(), &evt_tx)
        .await;
    let mut wakeup_tools = WakeupToolRegistry::with_data_dir(agy_data_dir.clone());
    let mut bg_tracker = BackgroundTaskTracker::default();
    struct HistoricalBgStart {
        description: Option<String>,
        log_path: Option<String>,
        expires_at: Option<DateTime<Utc>>,
        created_at: Option<DateTime<Utc>>,
        is_recurring: bool,
    }
    let mut historical_started: HashMap<String, HistoricalBgStart> = HashMap::new();
    let mut historical_finished: HashMap<String, bool> = HashMap::new();
    for delta in historical_bg_deltas {
        match delta {
            BgTaskDelta::Started {
                task_id,
                description,
                log_path,
                expires_at,
                created_at,
                is_recurring,
                ..
            } => {
                historical_started.insert(
                    task_id,
                    HistoricalBgStart {
                        description,
                        log_path,
                        expires_at,
                        created_at,
                        is_recurring,
                    },
                );
            }
            BgTaskDelta::Completed { task_id, canceled } => {
                historical_finished.insert(task_id.clone(), canceled);
                bg_tracker.mark_finished(task_id);
            }
            BgTaskDelta::SubagentSpawned {
                subagent_id,
                role,
                prompt_preview,
            } => {
                register_agy_subagent_monitor_in_dir(
                    &cfg.agent_id,
                    &subagent_id,
                    &role,
                    &prompt_preview,
                    true,
                    false,
                    Some(agy_data_dir.as_path()),
                    &mut subagent_monitors,
                    &evt_tx,
                )
                .await;
            }
            BgTaskDelta::SubagentsCanceled { ids } => {
                cancel_agy_subagent_monitors(ids.as_deref(), &mut subagent_monitors, &evt_tx).await;
            }
            BgTaskDelta::SubagentMessaged { .. }
            | BgTaskDelta::WakeupActivity
            | BgTaskDelta::Compacting { .. }
            | BgTaskDelta::Compacted { .. } => {}
        }
    }
    let now_utc = Utc::now();
    let mut stale_settlements: Vec<(String, ToolCallStatus)> = Vec::new();
    for persisted in &cfg.persisted_running_bg_tasks {
        let Some(ref bg_info) = persisted.info else {
            if is_reattached {
                tool_cache.insert(persisted.call_id.clone(), persisted.detail.clone());
            } else {
                stale_settlements.push((persisted.call_id.clone(), ToolCallStatus::Failed));
            }
            continue;
        };
        let tid_opt = bg_info
            .task_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        if let Some(ref tid) = tid_opt
            && let Some(&canceled) = historical_finished.get(tid)
        {
            stale_settlements.push((
                persisted.call_id.clone(),
                if canceled {
                    ToolCallStatus::Failed
                } else {
                    ToolCallStatus::Completed
                },
            ));
        } else if !is_reattached {
            stale_settlements.push((persisted.call_id.clone(), ToolCallStatus::Failed));
        } else if let Some(ref tid) = tid_opt
            && let Some(hist) = historical_started.get(tid)
        {
            if is_one_shot_timer_expired(hist.expires_at, now_utc) {
                bg_tracker.mark_finished(tid.clone());
                stale_settlements.push((persisted.call_id.clone(), ToolCallStatus::Completed));
            } else {
                let stale_non_timer = is_stale_non_timer_bg_task(
                    hist.expires_at,
                    hist.created_at,
                    hist.is_recurring,
                    hist.description.as_deref(),
                    hist.log_path.as_deref().or(bg_info.log_path.as_deref()),
                    now_utc,
                );
                wakeup_tools.register_synthetic_bg_task(
                    &persisted.call_id,
                    persisted.detail.clone(),
                    bg_info.clone(),
                );
                tool_cache.insert(persisted.call_id.clone(), persisted.detail.clone());
                bg_tracker.record_started_with_options(
                    tid.clone(),
                    Some(persisted.call_id.clone()),
                    bg_info.log_path.clone(),
                    Some(bg_info.clone()),
                    hist.expires_at,
                    !stale_non_timer,
                );
            }
        } else {
            wakeup_tools.register_synthetic_bg_task(
                &persisted.call_id,
                persisted.detail.clone(),
                bg_info.clone(),
            );
            tool_cache.insert(persisted.call_id.clone(), persisted.detail.clone());
            if let Some(tid) = tid_opt {
                bg_tracker.record_started_with_options(
                    tid,
                    Some(persisted.call_id.clone()),
                    bg_info.log_path.clone(),
                    Some(bg_info.clone()),
                    None,
                    false,
                );
            }
        }
    }
    if is_reattached {
        for (tid, hist) in historical_started {
            if historical_finished.contains_key(&tid) || bg_tracker.tasks.contains_key(&tid) {
                continue;
            }
            if is_one_shot_timer_expired(hist.expires_at, now_utc) {
                bg_tracker.mark_finished(tid);
                continue;
            }
            let stale_non_timer = is_stale_non_timer_bg_task(
                hist.expires_at,
                hist.created_at,
                hist.is_recurring,
                hist.description.as_deref(),
                hist.log_path.as_deref(),
                now_utc,
            );
            let bg_info = BackgroundTaskInfo {
                task_id: Some(tid.clone()),
                label: hist.description,
                log_path: hist.log_path.clone(),
            };
            bg_tracker.record_started_with_options(
                tid,
                None,
                hist.log_path,
                Some(bg_info),
                hist.expires_at,
                !stale_non_timer,
            );
        }
    }
    let reconciled_stale = !stale_settlements.is_empty();
    if reconciled_stale {
        let _ = evt_tx
            .send(DriverEvent::ReconcileBackgroundTasks(stale_settlements))
            .await;
    }
    let running_reattach_subagents = subagent_monitors
        .values()
        .filter(|entry| entry.desc.status == orbit_protocol::ProviderSubagentStatus::Running)
        .count() as u32;
    let initial_waiting_summary = {
        let mut s = bg_tracker.blocking_waiting_summary();
        s.subagents = running_reattach_subagents;
        s
    };
    let has_blocking_bg = !initial_waiting_summary.is_empty();
    let autonomous_waiting_summary =
        (is_reattached && has_blocking_bg).then_some(initial_waiting_summary);
    let mut last_foreground_wait_summary: Option<orbit_protocol::AgentWaitingSummary> = None;
    let autonomous_turn_id = if is_reattached && has_blocking_bg {
        let wait_tid = format!("bgwait_{}", uuid::Uuid::new_v4().simple());
        if cfg.persisted_bg_wait || reconciled_stale {
            last_foreground_wait_summary = Some(initial_waiting_summary);
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Waiting {
                    turn_id: Some(wait_tid.clone()),
                    waiting_on: initial_waiting_summary,
                }))
                .await;
        }
        Some(wait_tid)
    } else {
        if is_reattached && (cfg.persisted_bg_wait || reconciled_stale) {
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                .await;
        }
        None
    };
    let foreground_bg_wait = is_reattached
        && active_turn_id.is_some()
        && (cfg.persisted_bg_wait || reconciled_stale)
        && has_blocking_bg;
    prune_terminal_subagent_monitors_default(&mut subagent_monitors);
    let brain_watch = AgyBrainWatcher::global().subscribe(collect_agy_watch_targets(
        &transcript_monitor,
        &subagent_monitors,
    ));
    if !is_reattached || cfg.persisted_initializing {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }

    let Some(mut core) = ActorRuntimeCore::init_for_session(
        "Antigravity",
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
    core.tool_cache = tool_cache;

    let mut pending_perms: HashMap<String, PendingPerm> = HashMap::new();
    let mut pending_gate_order: VecDeque<String> = VecDeque::new();
    if is_reattached {
        for p in &cfg.persisted_reattach_state.persisted_pending_permissions {
            if p.resolved {
                core.resolved_perms.record(
                    p.provider_rpc_id_json.clone(),
                    p.source_shim_seq,
                    p.request_id.clone(),
                );
                continue;
            }
            if let (Ok(rpc_id), Ok(perm_options)) = (
                serde_json::from_str::<Value>(&p.provider_rpc_id_json),
                serde_json::from_str::<crate::AcpPermissionOptions>(&p.provider_routing_json),
            ) && !rpc_id.is_null()
            {
                pending_perms.insert(
                    p.request_id.clone(),
                    PendingPerm {
                        rpc_id,
                        perm_options,
                        is_question: false,
                        raw_questions: Vec::new(),
                        source_shim_seq: p.source_shim_seq,
                    },
                );
                if !pending_gate_order.contains(&p.request_id) {
                    pending_gate_order.push_back(p.request_id.clone());
                }
            }
        }
    }

    let live_checkpoint_probe = AgyLiveCheckpointProbe::new(&agy_data_dir, &session_id);
    let mut state = AgyActorState {
        pending_handoff_context: cfg.fallback_handoff_context.clone(),
        mode: cfg.mode.clone(),
        cfg,
        shim,
        is_reattached,
        evt_tx,
        core,
        agy_data_dir,
        session_id,
        available_model_ids,
        canonical_base_ids,
        active_effort,
        current_base_model,
        next_rpc_id,
        pending_rpcs,
        inject_handoff_on_next_prompt,
        prompt_media_caps,
        recovered_missing_trajectory,
        deferred_shim_frames,
        reattach_boot_seq,
        active_turn_id,
        reattached_turn_in_flight,
        active_prompt_rpc_key,
        pending_fast_mode_rpcs: HashMap::new(),
        last_dispatched_prompt: None,
        seg_state,
        pending_perms,
        pending_plan_mode_switches: HashMap::new(),
        pending_control_batches: HashMap::new(),
        pending_elicits: HashMap::new(),
        pending_gate_order,
        superseded_prompt_rpcs: VecDeque::new(),
        concurrently_dispatched_rpc_keys: HashSet::new(),
        busy_retry_counts: HashMap::new(),
        subagent_monitors,
        transcript_monitor,
        live_checkpoint_probe,
        wakeup_tools,
        bg_tracker,
        autonomous_waiting_summary,
        last_foreground_wait_summary,
        autonomous_turn_id,
        autonomous_wakeup_source: None,
        foreground_bg_wait,
        last_acp_update_at: None,
        user_interrupted: false,
        turn_was_cancelled: false,
        cancelling_active_turn: false,
        cancel_deadline: None,
        pending_cancelled_partial_reply: None,
        pending_interrupted_reply_handoff: None,
        committed_turns: Vec::new(),
        current_turn_user_prompt: None,
        reset_session_on_cancel: false,
        last_stderr_notice: HashMap::new(),
        pending_self_heal: None,
        consecutive_self_heals: 0,
        last_ask_question_raw: None,
        replay_filter: PostWakeupAcpReplayFilter::default(),
        brain_watch,
        last_maintenance_poll: Instant::now(),
        suspended_live_turn: None,
    };

    if state.transcript_monitor.has_unconsumed_growth()
        && state.run_maintenance_pass(false).await.is_err()
    {
        return;
    }

    if state.is_reattached
        && !state.reattached_turn_in_flight
        && state.active_turn_id.is_none()
        && state.pending_perms.is_empty()
        && state.pending_elicits.is_empty()
    {
        if let Some(already) = state
            .core
            .reattach_router
            .pop_ready_at_boot(state.core.boot_seq)
        {
            state
                .activate_reattach_turn(already, false, false, false)
                .await;
        } else if !state.core.is_replaying()
            && !state.core.uncertain_prompts.has_new_turn()
            && let Some(next_q) = state.core.pop_next_queued_prompt()
            && state
                .dispatch_queued_prompt(next_q, true, true, true)
                .await
                .is_err()
        {
            return;
        }
    }

    if let Some(ref tx) = ready_tx {
        let _ = tx.send(crate::driver::DriverReadiness::Ready);
    }

    loop {
        if state.core.pending_frame_boundary.is_some_and(|seq| {
            state
                .deferred_shim_frames
                .iter()
                .filter_map(ShimFrame::seq)
                .min()
                .is_some_and(|min_seq| seq >= min_seq)
        }) {
            state.core.pending_frame_boundary = None;
        } else {
            state.core.flush_frame_boundary_if_safe(&state.evt_tx).await;
        }
        if !state.core.is_replaying() {
            state
                .core
                .reconcile_reattach_control_if_due(&state.shim, &state.evt_tx, |tf, tv| {
                    apply_agy_settled_control_field(
                        tf,
                        tv,
                        &state.canonical_base_ids,
                        &mut state.mode,
                        &mut state.current_base_model,
                        &mut state.active_effort,
                        &mut state.cfg.fast_mode,
                    )
                })
                .await;
            if state.suspended_live_turn.is_some()
                && (state.active_turn_id.is_none() || state.core.active_turn_is_historical_recovery)
            {
                if state.core.active_turn_is_historical_recovery {
                    if let Some(prev_tid) = state.active_turn_id.as_ref() {
                        state
                            .core
                            .historical_turn_steps
                            .insert(prev_tid.clone(), state.seg_state.step_seq);
                    }
                    finalize_agy_stream_segments(&mut state.seg_state, &state.evt_tx).await;
                }
                if let Some(suspended) = state.suspended_live_turn.take() {
                    state.core.active_turn_is_historical_recovery = false;
                    let tid = state.restore_suspended_turn_fields(suspended, None, false);
                    emit_turn_activated(&state.evt_tx, &tid, None).await;
                }
            }
            if state.core.boot_deferred_drain_pending {
                state.core.boot_deferred_drain_pending = false;
                if state.active_turn_id.is_none()
                    && state.autonomous_turn_id.is_none()
                    && !state.reattached_turn_in_flight
                    && state.pending_perms.is_empty()
                    && state.pending_elicits.is_empty()
                    && !state.core.reattach_router.has_pending_turns()
                    && !state.core.uncertain_prompts.has_new_turn()
                    && let Some(next_q) = state.core.pop_next_queued_prompt()
                    && state
                        .dispatch_queued_prompt(next_q, true, true, true)
                        .await
                        .is_err()
                {
                    break;
                }
            }
        }
        let wake_deadline = state.compute_next_wake_deadline();
        let Some(reattach_ready_before_rx) = state
            .core
            .check_reattach_ready_before_rx(&state.shim, &state.evt_tx)
            .await
        else {
            break;
        };
        let reattach_retry_at = state.core.reattach_control_reconcile.retry_deadline();
        let uncertain_wake_at = state.core.sync_uncertain_wake_deadline(
            state.active_turn_id.is_none() && state.active_prompt_rpc_key.is_none(),
        );
        let settlement_retry_at = state.core.sync_settlement_retry_deadline();
        tokio::select! {
            biased;
            _ = wait_deadline(reattach_retry_at), if reattach_retry_at.is_some() => {}
            _ = wait_deadline(uncertain_wake_at), if uncertain_wake_at.is_some() => {
                match state.core.step_uncertain_wake(&state.shim, &state.evt_tx).await {
                    UncertainWakeStep::Done => {}
                    UncertainWakeStep::Promote { dispatch, drain_after } => {
                        let _ = state
                            .promote_uncertain_turn(
                                dispatch,
                                state.seg_state.current_frame_seq,
                                true,
                                false,
                                false,
                                false,
                            )
                            .await;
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
                        let (drain_shim_key, emit_activated_msg) =
                            derive_queued_drain_shim_key(&next_q, &state.busy_retry_counts);
                        if state
                            .dispatch_prompt_with_opts(
                                next_q,
                                drain_shim_key,
                                emit_activated_msg,
                                None,
                                None,
                                AgyPromptDispatchOpts {
                                    apply_session_handoff: false,
                                    apply_interrupted_handoff: false,
                                    begin_wakeup_tools: false,
                                    record_concurrent_key: false,
                                    record_seen_prompt_id: false,
                                    drop_superseded_on_closed: false,
                                    emit_exited_on_fatal: false,
                                    fatal_on_any_err: false,
                                    drop_queued_on_closed: false,
                                    record_uncertain_on_timeout: true,
                                },
                            )
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    UncertainWakeStep::FatalExit => break,
                }
            }
            maybe_cmd = cmd_rx.recv(), if state.core.can_accept_commands() && state.deferred_shim_frames.is_empty() => {
                let Some(cmd) = maybe_cmd else { break; };
                if !state.handle_command(cmd).await {
                    break;
                }
            }
            maybe_frame = async {
                if !state.core.ready_replay_frames.is_empty()
                    || reattach_ready_before_rx
                    || !state.deferred_shim_frames.is_empty()
                {
                    None
                } else {
                    state.shim.rx.recv().await
                }
            } => {
                let next_raw_frame = if state.core.ready_replay_frames.is_empty()
                    && !reattach_ready_before_rx
                {
                    state.deferred_shim_frames.pop_front().or(maybe_frame)
                } else {
                    maybe_frame
                };
                let frame = match state
                    .core
                    .resolve_next_shim_frame(
                        &state.shim,
                        reattach_ready_before_rx,
                        next_raw_frame,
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
                                    let _ = state
                                        .promote_uncertain_turn(u, None, true, true, true, false)
                                        .await;
                                }
                                continue;
                            }
                            EofAttributionStep::ProceedExit { promote_before_drop } => {
                                if let Some(u) = promote_before_drop {
                                    let _ = state
                                        .promote_uncertain_turn(u, None, true, true, true, false)
                                        .await;
                                }
                                state
                                    .drain_superseded_prompts(AgentMessageDeliveryStatus::Dropped)
                                    .await;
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
                        let _ = state
                            .promote_uncertain_turn(
                                dispatch,
                                frame.seq(),
                                true,
                                false,
                                false,
                                false,
                            )
                            .await;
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
            _ = state.brain_watch.recv() => {
                state.last_maintenance_poll = Instant::now();
                if state.run_maintenance_pass(true).await.is_err() {
                    break;
                }
            }
            _ = wait_deadline(wake_deadline), if wake_deadline.is_some() => {
                state.last_maintenance_poll = Instant::now();
                if state.run_maintenance_pass(true).await.is_err() {
                    break;
                }
            }
            _ = wait_deadline(state.cancel_deadline), if state.cancel_deadline.is_some() => {
                if !state.handle_cancel_deadline().await {
                    break;
                }
            }
            _ = wait_deadline(settlement_retry_at), if settlement_retry_at.is_some() => {
                state
                    .core
                    .retry_failed_control_settlements(&state.shim, &state.evt_tx, |tf, tv| {
                        apply_agy_settled_control_field(
                            tf,
                            tv,
                            &state.canonical_base_ids,
                            &mut state.mode,
                            &mut state.current_base_model,
                            &mut state.active_effort,
                            &mut state.cfg.fast_mode,
                        )
                    })
                    .await;
            }
        }
    }
}
