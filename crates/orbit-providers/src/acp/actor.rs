//! Unified ACP actor loop shared by Generic ACP (`acp_generic`) and all 9 built-in ACP
//! providers (`acp_providers`).

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::Ordering;
use std::time::Duration;

use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, ReasoningEffort, SessionMode,
};
use orbit_shim::{ShimClient, ShimFrame};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use tracing::{debug, warn};

use crate::attachments::AcpPromptMediaCaps;
use crate::driver::{
    ActorRuntimeCore, ConfirmUncertainStep, ControlCommandReceipt, DriverCommand, DriverEvent,
    DriverReadiness, EofAttributionStep, FrameAttributionStep, FrameUncertainStep,
    NextShimFrameAction, PendingControlBatch, QueuedDriverPrompt, ReattachSegmentGuard, RpcId,
    SessionLaunchConfig, SessionRpcRegistry, UncertainPreSendResolution, UncertainPromptDispatch,
    UncertainWakeStep, deferred_priority_for, emit_prompt_delivery, emit_turn_activated,
    emit_turn_running_dispatched, handle_query_write_status, resolve_reattach_replay_bounds,
    settle_detached_control_rpc, settle_online_control_batch, wait_deadline,
};

use super::handlers::{
    AcpSettingEffect, emit_post_permission_status, handle_acp_permission_request,
    handle_acp_session_update, handle_acp_usage_session_update, parse_acp_usage_value,
    start_acp_runtime_settings,
};
use super::protocol::{
    AcpConfigOptionMeta, AcpDialect, AcpResumeMethod, AcpStreamSegmentState,
    AcpTurnUsageAccumulator, PendingAcpPerm, PendingAcpPlanModeSwitch, SuspendedAcpLiveTurn,
    dispatch_acp_prompt, dispatch_acp_prompt_inner, is_missing_session_error, kill_and_wait_shim,
    open_acp_session, parse_config_options, prepend_handoff_context, reply_method_not_found,
    send_acp_initialize, send_runtime_acp_control_rpc, should_retry_gemini_acp_flag,
};

/// Result of attempting to dispatch a queued prompt from `AcpActorState`.
enum QueuedDispatchOutcome {
    /// Prompt was dispatched, deferred into `uncertain_prompts` on timeout, or dropped on
    /// recoverable non-fatal error; actor loop continues.
    Continue,
    /// Shim transport closed (`ShimError::ChannelClosed`); actor emitted cleanup + `Exited`
    /// and must terminate.
    FatalExit,
}

/// Consolidated runtime state for the unified ACP actor loop so repeated state transitions
/// (uncertain prompt promotion, queued dispatch, reattach turn activation, fail-closed exits)
/// live in one authoritative place instead of being copy-pasted across select arms.
struct AcpActorState {
    dialect: AcpDialect,
    cfg: SessionLaunchConfig,
    shim: ShimClient,
    evt_tx: mpsc::Sender<DriverEvent>,
    core: ActorRuntimeCore,
    next_rpc_id: i64,
    pending_rpcs: HashMap<String, oneshot::Sender<Result<Value, Value>>>,
    session_id: String,
    current_model: Option<String>,
    available_modes: Vec<String>,
    config_options: Vec<AcpConfigOptionMeta>,
    has_native_models_object: bool,
    supports_session_close: bool,
    tool_raw_cache: crate::driver::ToolCallCache<Value>,
    mode: SessionMode,
    active_effort: Option<ReasoningEffort>,
    prompt_media_caps: AcpPromptMediaCaps,
    inject_handoff_on_next_prompt: bool,
    pending_handoff_context: Option<String>,
    pending_system_prompt: Option<String>,
    recovered_missing_session: bool,
    active_turn_id: Option<String>,
    reattached_turn_in_flight: bool,
    active_prompt_rpc_key: Option<String>,
    last_dispatched_prompt: Option<QueuedDriverPrompt>,
    user_interrupted: bool,
    cancelling_active_turn: bool,
    cancel_deadline: Option<tokio::time::Instant>,
    unsolicited_finalize_deadline: Option<tokio::time::Instant>,
    seg_state: AcpStreamSegmentState,
    turn_usage: AcpTurnUsageAccumulator,
    pending_perms: HashMap<String, PendingAcpPerm>,
    pending_perm_order: VecDeque<String>,
    suspended_live_turn: Option<SuspendedAcpLiveTurn>,
    pending_plan_mode_switches: HashMap<String, PendingAcpPlanModeSwitch>,
    pending_control_batches: HashMap<String, PendingControlBatch<AcpSettingEffect>>,
    acp_cb_host: crate::acp_callbacks::AcpCallbackHost,
}

impl AcpActorState {
    fn prepare_effective_prompt(&mut self, raw_prompt: String) -> String {
        let mut effective = if self.inject_handoff_on_next_prompt {
            self.inject_handoff_on_next_prompt = false;
            prepend_handoff_context(self.pending_handoff_context.take(), &raw_prompt)
        } else {
            raw_prompt
        };
        if let Some(sys) = self.pending_system_prompt.take() {
            effective = format!("[System Instructions]\n{sys}\n\n{effective}");
        }
        effective
    }

    async fn finalize_and_emit_unexpected_exit(&mut self) {
        self.seg_state.finalize_all_messages(&self.evt_tx).await;
        let _ = self.evt_tx.send(DriverEvent::Exited { code: None }).await;
    }

    async fn drop_all_and_unexpected_exit(&mut self) {
        self.core
            .drop_all_pending_and_active_prompts(self.active_turn_id.as_deref(), &self.evt_tx)
            .await;
        self.finalize_and_emit_unexpected_exit().await;
    }

    async fn send_session_cancel(&self) -> bool {
        let cancel = json!({
            "jsonrpc": "2.0",
            "method": "session/cancel",
            "params": { "sessionId": self.session_id }
        })
        .to_string();
        self.shim.write_stdin_line(cancel).await.is_ok()
    }

    async fn start_runtime_settings(
        &mut self,
        new_mode: Option<SessionMode>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        ack: Option<ControlCommandReceipt>,
    ) {
        if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
            start_acp_runtime_settings(
                &self.dialect,
                &self.shim,
                &self.evt_tx,
                &self.session_id,
                &self.available_modes,
                &self.config_options,
                self.has_native_models_object,
                &mut self.next_rpc_id,
                &mut self.core.rpc_registry,
                &mut self.mode,
                &mut self.current_model,
                &mut self.active_effort,
                &mut self.pending_control_batches,
                new_mode,
                model,
                effort,
                ack,
            )
            .await;
        }
    }

    async fn restore_suspended_live_turn(
        &mut self,
        mut suspended: SuspendedAcpLiveTurn,
        frame_seq: Option<u64>,
    ) {
        if frame_seq.is_some() {
            suspended.seg_state.current_frame_seq = frame_seq;
        }
        self.core.active_turn_is_historical_recovery = false;
        self.reattached_turn_in_flight = suspended.reattached_turn_in_flight;
        self.active_prompt_rpc_key = suspended.active_prompt_rpc_key;
        self.active_turn_id = Some(suspended.turn_id.clone());
        self.core.active_turn_message_ids = suspended.message_ids;
        self.seg_state = suspended.seg_state;
        self.turn_usage = suspended.turn_usage;
        emit_turn_activated(&self.evt_tx, &suspended.turn_id, None).await;
    }

    async fn cancel_pending_perms(&mut self) {
        self.pending_perm_order.clear();
        for (_, p) in self.pending_perms.drain() {
            let resp = json!({
                "jsonrpc": "2.0",
                "id": p.rpc_id,
                "result": {
                    "outcome": { "outcome": "cancelled" }
                }
            })
            .to_string();
            let _ = self.shim.write_stdin_line(resp).await;
        }
    }

    async fn promote_uncertain_prompt(
        &mut self,
        u: UncertainPromptDispatch,
        cur_frame_seq: Option<u64>,
        resolve_rpc_from_registry: bool,
    ) {
        self.unsolicited_finalize_deadline = None;
        self.seg_state.finalize_all_messages(&self.evt_tx).await;
        self.core.seen_prompt_ids.record(u.message_id.as_deref());
        self.cancelling_active_turn = false;
        self.cancel_deadline = None;
        self.user_interrupted = false;
        self.active_turn_id = Some(u.turn_id.clone());
        let resolved_rpc_key = if resolve_rpc_from_registry {
            u.rpc_key
                .or_else(|| self.core.rpc_registry.prompt_rpc_for_turn(&u.turn_id))
        } else {
            u.rpc_key
        };
        self.reattached_turn_in_flight = resolved_rpc_key.is_none();
        self.active_prompt_rpc_key = resolved_rpc_key;
        self.core.active_turn_message_ids = u.message_ids.clone();
        self.last_dispatched_prompt = Some(QueuedDriverPrompt {
            turn_id: u.turn_id.clone(),
            prompt: u.prompt,
            message_ids: u.message_ids,
            message_id: u.message_id.clone(),
        });
        self.seg_state.reset_for_turn(&u.turn_id);
        self.seg_state.current_frame_seq = cur_frame_seq;
        self.turn_usage = AcpTurnUsageAccumulator::default();
        emit_turn_running_dispatched(
            &self.evt_tx,
            &u.turn_id,
            u.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
    }

    async fn activate_already_dispatched_turn(
        &mut self,
        already: QueuedDriverPrompt,
        frame_seq: Option<u64>,
    ) {
        self.user_interrupted = false;
        self.core.active_turn_is_historical_recovery = false;
        if self
            .suspended_live_turn
            .as_ref()
            .is_some_and(|s| s.turn_id == already.turn_id)
            && let Some(mut suspended) = self.suspended_live_turn.take()
        {
            suspended.seg_state.current_frame_seq = frame_seq;
            self.reattached_turn_in_flight = suspended.reattached_turn_in_flight;
            self.active_prompt_rpc_key = suspended.active_prompt_rpc_key;
            self.active_turn_id = Some(suspended.turn_id);
            self.core.active_turn_message_ids = if !suspended.message_ids.is_empty() {
                suspended.message_ids
            } else {
                already.message_ids
            };
            self.seg_state = suspended.seg_state;
            self.turn_usage = suspended.turn_usage;
        } else {
            self.reattached_turn_in_flight = true;
            self.active_turn_id = Some(already.turn_id.clone());
            self.active_prompt_rpc_key =
                self.core.rpc_registry.prompt_rpc_for_turn(&already.turn_id);
            self.core.active_turn_message_ids = already.message_ids;
            let step_seq = self
                .core
                .historical_turn_steps
                .get(&already.turn_id)
                .copied()
                .unwrap_or(0);
            self.seg_state
                .reset_for_turn_with_step(&already.turn_id, step_seq);
            self.turn_usage = AcpTurnUsageAccumulator::default();
            self.seg_state.hydrate_turn_open_segments(
                self.dialect.slug(),
                &already.turn_id,
                self.core.boot_seq,
                &mut self.core.historical_open_segments,
            );
            self.seg_state.current_frame_seq = frame_seq;
        }
        emit_turn_running_dispatched(
            &self.evt_tx,
            &already.turn_id,
            already.message_id,
            &self.core.active_turn_message_ids,
        )
        .await;
    }

    /// Dispatches a queued prompt (`next_q`) with full `WriteAckTimedOut -> UncertainPromptTracker`
    /// protection and `ChannelClosed -> drop all + Exited` cleanup.
    async fn dispatch_queued_prompt(
        &mut self,
        next_q: QueuedDriverPrompt,
        apply_boot_prefixes: bool,
    ) -> QueuedDispatchOutcome {
        self.user_interrupted = false;
        self.unsolicited_finalize_deadline = None;
        self.seg_state.finalize_all_messages(&self.evt_tx).await;
        let effective_prompt = if apply_boot_prefixes {
            self.prepare_effective_prompt(next_q.prompt)
        } else {
            next_q.prompt
        };
        self.core.active_turn_message_ids = next_q.message_ids.clone();
        self.last_dispatched_prompt = Some(QueuedDriverPrompt {
            turn_id: next_q.turn_id.clone(),
            prompt: effective_prompt.clone(),
            message_ids: next_q.message_ids.clone(),
            message_id: next_q.message_id.clone(),
        });
        let mut attempted_rpc_id: Option<i64> = None;
        if let Err(err) = dispatch_acp_prompt_inner(
            &self.shim,
            &self.session_id,
            self.cfg.attachments_dir.as_deref(),
            self.prompt_media_caps,
            &mut self.next_rpc_id,
            &mut self.core.rpc_registry,
            &mut self.active_turn_id,
            &mut self.active_prompt_rpc_key,
            &mut self.seg_state,
            &self.evt_tx,
            next_q.turn_id.clone(),
            effective_prompt.clone(),
            next_q.message_id.clone(),
            Some(next_q.message_id.clone()),
            None,
            None,
            Some(&mut attempted_rpc_id),
        )
        .await
        {
            let dropped = std::mem::take(&mut self.core.active_turn_message_ids);
            self.last_dispatched_prompt = None;
            if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                self.core.uncertain_prompts.push(UncertainPromptDispatch {
                    turn_id: next_q.turn_id,
                    message_id: next_q.message_id,
                    message_ids: next_q.message_ids,
                    prompt: effective_prompt,
                    rpc_key: attempted_rpc_id.map(|id| RpcId::Num(id).as_key()),
                    rpc_u64: None,
                    is_mid_turn_inject: false,
                    codex_next_had_plan_collab: false,
                });
            } else {
                emit_prompt_delivery(
                    &self.evt_tx,
                    &next_q.turn_id,
                    &dropped,
                    AgentMessageDeliveryStatus::Dropped,
                    None,
                )
                .await;
                if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                    self.core.drop_queued_prompts(&self.evt_tx).await;
                    self.finalize_and_emit_unexpected_exit().await;
                    return QueuedDispatchOutcome::FatalExit;
                }
            }
            return QueuedDispatchOutcome::Continue;
        }
        emit_prompt_delivery(
            &self.evt_tx,
            &next_q.turn_id,
            &self.core.active_turn_message_ids,
            AgentMessageDeliveryStatus::Dispatched,
            None,
        )
        .await;
        QueuedDispatchOutcome::Continue
    }
}

fn apply_settled_acp_field(
    mode: &mut SessionMode,
    current_model: &mut Option<String>,
    active_effort: &mut Option<ReasoningEffort>,
    tf: &str,
    tv: &str,
) -> Option<SessionMode> {
    match tf {
        "mode" => serde_json::from_str::<SessionMode>(tv).ok().inspect(|md| {
            *mode = md.clone();
        }),
        "model" if !tv.is_empty() => {
            *current_model = Some(tv.to_string());
            None
        }
        "effort" => {
            if let Ok(eff) = serde_json::from_str::<ReasoningEffort>(tv) {
                *active_effort = Some(eff);
            }
            None
        }
        _ => None,
    }
}

#[cfg(all(test, unix))]
pub(crate) async fn run_acp_actor(
    dialect: AcpDialect,
    cfg: SessionLaunchConfig,
    shim: ShimClient,
    is_reattached: bool,
    cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    run_acp_actor_with_readiness(dialect, cfg, shim, is_reattached, cmd_rx, evt_tx, None).await;
}

pub(crate) async fn run_acp_actor_with_readiness(
    dialect: AcpDialect,
    cfg: SessionLaunchConfig,
    mut shim: ShimClient,
    is_reattached: bool,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
    ready_tx: Option<tokio::sync::watch::Sender<DriverReadiness>>,
) {
    let mut rpc_registry = SessionRpcRegistry::from_session_config(&cfg, &shim, is_reattached);
    let mut next_rpc_id: i64 = rpc_registry.initial_next_rpc_id(is_reattached, 100_000, 1);
    let mut pending_rpcs: HashMap<String, oneshot::Sender<Result<Value, Value>>> = HashMap::new();
    let mut inject_handoff_on_next_prompt = false;
    let mut prompt_media_caps = AcpPromptMediaCaps::default();
    let mut recovered_missing_session = false;
    let pending_handoff_context = cfg.fallback_handoff_context.clone();
    let pending_system_prompt = if dialect.system_prompt_via_session_meta() {
        None
    } else {
        cfg.system_prompt_append
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
    };

    let (
        session_id,
        current_model,
        available_modes,
        config_options,
        available_models,
        has_native_models_object,
        supports_session_close,
    ) = if is_reattached && let Some(ref sid) = cfg.resume_session_id {
        (
            sid.clone(),
            cfg.model.clone(),
            Vec::new(),
            Vec::new(),
            Vec::new(),
            !dialect.prefers_model_config_option(),
            dialect.prefers_model_config_option(),
        )
    } else {
        // 1. ACP `initialize` handshake (with Gemini CLI `--experimental-acp` -> `--acp` fallback)
        let init_res = match send_acp_initialize(
            &dialect,
            &mut shim,
            &mut next_rpc_id,
            &mut rpc_registry,
            &mut pending_rpcs,
            &cfg.shim_seq_tracker,
        )
        .await
        {
            Ok(v) => v,
            Err(first_err)
                if should_retry_gemini_acp_flag(dialect.provider_kind(), first_err.message()) =>
            {
                warn!(
                    agent_id = %cfg.agent_id,
                    error = %first_err,
                    "Gemini CLI rejected --experimental-acp; retrying with --acp"
                );
                kill_and_wait_shim(&mut shim).await;
                cfg.shim_seq_tracker.store(0, Ordering::Relaxed);
                pending_rpcs.clear();
                match dialect
                    .spawn_fresh_shim(&cfg, Some(vec!["--acp".to_string()]))
                    .await
                {
                    Ok(mut retry_shim) => {
                        rpc_registry.reset_for_fresh_shim(&retry_shim);
                        next_rpc_id = 1;
                        match send_acp_initialize(
                            &dialect,
                            &mut retry_shim,
                            &mut next_rpc_id,
                            &mut rpc_registry,
                            &mut pending_rpcs,
                            &cfg.shim_seq_tracker,
                        )
                        .await
                        {
                            Ok(v) => {
                                shim = retry_shim;
                                v
                            }
                            Err(e) => {
                                kill_and_wait_shim(&mut retry_shim).await;
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                        message: format!(
                                            "{} ACP initialize failed: {e}",
                                            dialect.display_name()
                                        ),
                                        recoverable: false,
                                    }))
                                    .await;
                                return;
                            }
                        }
                    }
                    Err(e) => {
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                message: format!(
                                    "{} retry shim failed: {e}",
                                    dialect.display_name()
                                ),
                                recoverable: false,
                            }))
                            .await;
                        return;
                    }
                }
            }
            Err(err) => {
                warn!(
                    agent_id = %cfg.agent_id,
                    provider = %dialect.log_id(),
                    error = %err,
                    "ACP initialize failed"
                );
                if !is_reattached {
                    kill_and_wait_shim(&mut shim).await;
                }
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                        message: format!("{} ACP initialize failed: {err}", dialect.display_name()),
                        recoverable: false,
                    }))
                    .await;
                return;
            }
        };

        // Per ACP specification, `agentCapabilities.loadSession` defaults to `false` when
        // omitted, while newer ACP servers (such as DeepSeek Harness) advertise
        // `agentCapabilities.sessionCapabilities.resume` instead of `loadSession`.
        let supports_load = init_res
            .pointer("/agentCapabilities/loadSession")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let supports_resume = init_res
            .pointer("/agentCapabilities/sessionCapabilities/resume")
            .is_some_and(|v| v.is_object() || v.as_bool() == Some(true));
        let supports_session_close = init_res
            .pointer("/agentCapabilities/sessionCapabilities/close")
            .is_some_and(|v| v.is_object() || v.as_bool() == Some(true));
        prompt_media_caps = AcpPromptMediaCaps::from_acp_initialize(&init_res);
        let resume_target = cfg.resume_session_id.as_deref().and_then(|sid| {
            if supports_load {
                Some((sid, AcpResumeMethod::Load))
            } else if supports_resume {
                Some((sid, AcpResumeMethod::Resume))
            } else {
                None
            }
        });
        if cfg.resume_session_id.is_some() && resume_target.is_none() {
            inject_handoff_on_next_prompt = true;
        }

        // 2. Open session (`session/load` or `session/resume` with transparent `session/new`
        //    + handoff fallback)
        let opened = match open_acp_session(
            &dialect,
            &cfg,
            &mut shim,
            &mut next_rpc_id,
            &mut rpc_registry,
            &mut pending_rpcs,
            resume_target,
            cfg.model.as_deref(),
            cfg.effort,
            &cfg.mode,
        )
        .await
        {
            Ok(s) => s,
            Err(first_err) if resume_target.is_some() && !first_err.is_persist_failed() => {
                warn!(
                    agent_id = %cfg.agent_id,
                    provider = %dialect.log_id(),
                    old_session_id = ?resume_target.map(|(sid, _)| sid),
                    error = %first_err,
                    "ACP session restore failed; transparently starting fresh session with handoff context"
                );
                if first_err.is_shim_dead() {
                    if !is_reattached {
                        kill_and_wait_shim(&mut shim).await;
                    }
                    match dialect.spawn_fresh_shim(&cfg, None).await {
                        Ok(fresh_shim) => {
                            shim = fresh_shim;
                            rpc_registry.reset_for_fresh_shim(&shim);
                            next_rpc_id = 1;
                            pending_rpcs.clear();
                            if let Err(reinit_err) = send_acp_initialize(
                                &dialect,
                                &mut shim,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut pending_rpcs,
                                &cfg.shim_seq_tracker,
                            )
                            .await
                            {
                                kill_and_wait_shim(&mut shim).await;
                                let _ = evt_tx
                                        .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                            message: format!(
                                                "{} session open failed: {first_err} (respawn initialize failed: {reinit_err})",
                                                dialect.display_name()
                                            ),
                                            recoverable: false,
                                        }))
                                        .await;
                                return;
                            }
                        }
                        Err(spawn_err) => {
                            let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                        message: format!(
                                            "{} session open failed: {first_err} (respawn failed: {spawn_err})",
                                            dialect.display_name()
                                        ),
                                        recoverable: false,
                                    }))
                                    .await;
                            return;
                        }
                    }
                }
                match open_acp_session(
                    &dialect,
                    &cfg,
                    &mut shim,
                    &mut next_rpc_id,
                    &mut rpc_registry,
                    &mut pending_rpcs,
                    None,
                    cfg.model.as_deref(),
                    cfg.effort,
                    &cfg.mode,
                )
                .await
                {
                    Ok(fresh) => {
                        inject_handoff_on_next_prompt = true;
                        recovered_missing_session = true;
                        let _ = evt_tx
                                .send(DriverEvent::Notice {
                                    level: "info".into(),
                                    message: format!(
                                        "Previous {} session could not be loaded; started a fresh session with conversation context restored.",
                                        dialect.display_name()
                                    ),
                                })
                                .await;
                        fresh
                    }
                    Err(e) => {
                        if !is_reattached {
                            kill_and_wait_shim(&mut shim).await;
                        }
                        let _ = evt_tx
                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                message: format!(
                                    "{} session open failed: {first_err} (fresh fallback: {e})",
                                    dialect.display_name()
                                ),
                                recoverable: false,
                            }))
                            .await;
                        return;
                    }
                }
            }
            Err(e) => {
                if !is_reattached {
                    kill_and_wait_shim(&mut shim).await;
                }
                let _ = evt_tx
                    .send(DriverEvent::StatusChanged(AgentStatus::Error {
                        message: format!("{} session open failed: {e}", dialect.display_name()),
                        recoverable: false,
                    }))
                    .await;
                return;
            }
        };

        (
            opened.session_id,
            opened.current_model,
            opened.available_modes,
            opened.config_options,
            opened.available_models,
            opened.has_native_models_object,
            supports_session_close,
        )
    };

    let _ = evt_tx
        .send(DriverEvent::SessionInitialized {
            persistence_ref: session_id.clone(),
            model: if is_reattached {
                None
            } else {
                current_model.clone()
            },
        })
        .await;
    if !available_models.is_empty() {
        let _ = evt_tx
            .send(DriverEvent::SessionModelsUpdated {
                models: available_models,
            })
            .await;
    }
    if !is_reattached || cfg.persisted_initializing {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }

    let mode = cfg.mode.clone();
    let active_effort = cfg.effort;
    let active_turn_id: Option<String> = if is_reattached {
        cfg.persisted_active_turn_id.clone()
    } else {
        None
    };
    let reattached_turn_in_flight = is_reattached && active_turn_id.is_some();
    let active_prompt_rpc_key: Option<String> = if is_reattached {
        active_turn_id
            .as_deref()
            .and_then(|tid| rpc_registry.prompt_rpc_for_turn(tid))
    } else {
        None
    };
    let mut seg_state = if let Some(ref tid) = active_turn_id {
        AcpStreamSegmentState {
            turn_tag: tid.clone(),
            step_seq: cfg.persisted_turn_step_seq,
            ..AcpStreamSegmentState::default()
        }
    } else {
        AcpStreamSegmentState::default()
    };
    if is_reattached {
        let reattach_boot_seq = resolve_reattach_replay_bounds(
            is_reattached,
            cfg.shim_after_seq,
            cfg.shim_seq_tracker.load(Ordering::Relaxed),
            shim.attach_ack_seq().unwrap_or(0),
        )
        .0;
        let implicit_prefix = active_turn_id
            .as_deref()
            .map(|tid| format!("{}_msg_{tid}_", dialect.slug()));
        for (mid, text) in &cfg.persisted_open_assistant_segments {
            if !mid.is_empty() {
                let prov = cfg
                    .persisted_reattach_state
                    .open_segment_provenance
                    .get(mid);
                let is_ambig = prov.is_some_and(|p| p.ambiguous_ring_evicted_legacy);
                let first_seq = prov.map(|p| p.effective_first_seq()).unwrap_or(0);
                if !is_ambig && first_seq > reattach_boot_seq {
                    seg_state
                        .deferred_open_segments
                        .insert(mid.clone(), text.clone());
                    continue;
                }
                if !is_ambig {
                    seg_state.msg_accum.insert(mid.clone(), text.clone());
                }
                if implicit_prefix
                    .as_deref()
                    .is_none_or(|pfx| mid.starts_with(pfx))
                {
                    seg_state.active_msg_id = Some(mid.clone());
                }
            }
        }
        seg_state.reattach_guard =
            ReattachSegmentGuard::new(&cfg.persisted_reattach_state.open_segment_provenance);
    }

    let mut pending_perms: HashMap<String, PendingAcpPerm> = HashMap::new();
    let mut pending_perm_order: VecDeque<String> = VecDeque::new();
    let Some(mut core) = ActorRuntimeCore::init_for_session(
        dialect.log_id(),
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
                    PendingAcpPerm {
                        rpc_id,
                        perm_options,
                        is_question: false,
                        raw_questions: Vec::new(),
                        source_shim_seq: p.source_shim_seq,
                    },
                );
                if !pending_perm_order.contains(&p.request_id) {
                    pending_perm_order.push_back(p.request_id.clone());
                }
            }
        }
    }

    let (mut acp_cb_host, mut acp_cb_reply_rx) =
        crate::acp_callbacks::AcpCallbackHost::new(cfg.cwd.clone());
    acp_cb_host.policy = cfg.sandbox.clone();
    acp_cb_host.proxy = cfg.egress_proxy_url.clone();

    let mut state = AcpActorState {
        dialect,
        cfg,
        shim,
        evt_tx,
        core,
        next_rpc_id,
        pending_rpcs,
        session_id,
        current_model,
        available_modes,
        config_options,
        has_native_models_object,
        supports_session_close,
        tool_raw_cache: crate::driver::ToolCallCache::default(),
        mode,
        active_effort,
        prompt_media_caps,
        inject_handoff_on_next_prompt,
        pending_handoff_context,
        pending_system_prompt,
        recovered_missing_session,
        active_turn_id,
        reattached_turn_in_flight,
        active_prompt_rpc_key,
        last_dispatched_prompt: None,
        user_interrupted: false,
        cancelling_active_turn: false,
        cancel_deadline: None,
        unsolicited_finalize_deadline: None,
        seg_state,
        turn_usage: AcpTurnUsageAccumulator::default(),
        pending_perms,
        pending_perm_order,
        suspended_live_turn: None,
        pending_plan_mode_switches: HashMap::new(),
        pending_control_batches: HashMap::new(),
        acp_cb_host,
    };

    // R15-01 / R16-01 / R17-01 / R20-01: Resume any already-dispatched follow-up turn ready at
    // `boot_seq` WITHOUT writing to stdin, or once replay finishes dispatch the highest-priority
    // persisted deferred prompt.
    if is_reattached
        && !state.reattached_turn_in_flight
        && state.active_turn_id.is_none()
        && state.pending_perms.is_empty()
    {
        if let Some(already) = state
            .core
            .reattach_router
            .pop_ready_at_boot(state.core.boot_seq)
        {
            state.activate_already_dispatched_turn(already, None).await;
        } else if !state.core.is_replaying()
            && !state.core.uncertain_prompts.has_new_turn()
            && let Some(next_q) = state.core.pop_next_queued_prompt()
            && matches!(
                state.dispatch_queued_prompt(next_q, true).await,
                QueuedDispatchOutcome::FatalExit
            )
        {
            return;
        }
    }

    if let Some(ref tx) = ready_tx {
        let _ = tx.send(DriverReadiness::Ready);
    }

    loop {
        state.core.flush_frame_boundary_if_safe(&state.evt_tx).await;

        if !state.core.is_replaying() {
            let mode_ref = &mut state.mode;
            let model_ref = &mut state.current_model;
            let effort_ref = &mut state.active_effort;
            state
                .core
                .reconcile_reattach_control_if_due(&state.shim, &state.evt_tx, |tf, tv| {
                    apply_settled_acp_field(mode_ref, model_ref, effort_ref, tf, tv)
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
                    state.seg_state.finalize_all_messages(&state.evt_tx).await;
                }
                if let Some(suspended) = state.suspended_live_turn.take() {
                    state.restore_suspended_live_turn(suspended, None).await;
                }
            }
            if state.core.boot_deferred_drain_pending {
                state.core.boot_deferred_drain_pending = false;
                if state.active_turn_id.is_none()
                    && !state.reattached_turn_in_flight
                    && state.pending_perms.is_empty()
                    && !state.core.reattach_router.has_pending_turns()
                    && !state.core.uncertain_prompts.has_new_turn()
                    && let Some(next_q) = state.core.pop_next_queued_prompt()
                    && matches!(
                        state.dispatch_queued_prompt(next_q, true).await,
                        QueuedDispatchOutcome::FatalExit
                    )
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
            state.active_turn_id.is_none() && state.active_prompt_rpc_key.is_none(),
        );
        let settlement_retry_at = state.core.sync_settlement_retry_deadline();
        let cancel_at = state.cancel_deadline;
        let unsolicited_finalize_at = state.unsolicited_finalize_deadline;

        tokio::select! {
            _ = wait_deadline(unsolicited_finalize_at), if unsolicited_finalize_at.is_some() => {
                state.unsolicited_finalize_deadline = None;
                if state.active_turn_id.is_none() && !state.reattached_turn_in_flight {
                    state.seg_state.finalize_all_messages(&state.evt_tx).await;
                }
            }
            _ = wait_deadline(reattach_retry_at), if reattach_retry_at.is_some() => {}
            Some(reply_line) = acp_cb_reply_rx.recv() => {
                if state.shim.write_stdin_line(reply_line).await.is_err() {
                    state.finalize_and_emit_unexpected_exit().await;
                    break;
                }
            }
            _ = wait_deadline(uncertain_wake_at), if uncertain_wake_at.is_some() => {
                match state.core.step_uncertain_wake(&state.shim, &state.evt_tx).await {
                    UncertainWakeStep::Done => {}
                    UncertainWakeStep::FatalExit => break,
                    UncertainWakeStep::Promote { dispatch, drain_after } => {
                        let cur_seq = state.seg_state.current_frame_seq;
                        state.promote_uncertain_prompt(dispatch, cur_seq, false).await;
                        if drain_after
                            && !state.core.drain_pending_attribution("wake", None, None, &state.evt_tx).await
                        {
                            break;
                        }
                    }
                    UncertainWakeStep::DispatchQueued(next_q) => {
                        if matches!(
                            state.dispatch_queued_prompt(next_q, false).await,
                            QueuedDispatchOutcome::FatalExit
                        ) {
                            break;
                        }
                    }
                }
            }
            maybe_cmd = cmd_rx.recv(), if state.core.can_accept_commands() => {
                let Some(cmd) = maybe_cmd else { break; };
                if !handle_acp_driver_command(&mut state, cmd).await {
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
                if !handle_acp_shim_step(&mut state, maybe_frame, reattach_ready_before_rx).await {
                    break;
                }
            }
            _ = wait_deadline(cancel_at), if cancel_at.is_some() => {
                state.cancel_deadline = None;
                state.unsolicited_finalize_deadline = None;
                state.cancelling_active_turn = false;
                state.reattached_turn_in_flight = false;
                state.active_prompt_rpc_key = None;
                state.user_interrupted = false;
                let timed_out_tid = state.active_turn_id.take();
                state.core.emit_settled_active_turn(timed_out_tid.as_deref(), &state.evt_tx).await;
                state.pending_perms.clear();
                state.pending_perm_order.clear();
                state.seg_state.finalize_all_messages(&state.evt_tx).await;
                if let Some(next_q) = state.core.pop_next_queued_prompt() {
                    let _ = state
                        .evt_tx
                        .send(DriverEvent::Notice {
                            level: "warning".into(),
                            message: "ACP cancel timed out waiting for turn settlement; resetting active turn state.".into(),
                        })
                        .await;
                    if matches!(
                        state.dispatch_queued_prompt(next_q, false).await,
                        QueuedDispatchOutcome::FatalExit
                    ) {
                        break;
                    }
                } else {
                    let _ = state
                        .evt_tx
                        .send(DriverEvent::Notice {
                            level: "warning".into(),
                            message: "ACP runtime did not respond to cancel within 10s; recycled runtime so the next message starts cleanly.".into(),
                        })
                        .await;
                    let _ = state
                        .evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                        .await;
                    let _ = state.shim.kill().await;
                    let _ = state.evt_tx.send(DriverEvent::Exited { code: None }).await;
                    break;
                }
            }
            _ = wait_deadline(settlement_retry_at), if settlement_retry_at.is_some() => {
                let mode_ref = &mut state.mode;
                let model_ref = &mut state.current_model;
                let effort_ref = &mut state.active_effort;
                state
                    .core
                    .retry_failed_control_settlements(&state.shim, &state.evt_tx, |tf, tv| {
                        apply_settled_acp_field(mode_ref, model_ref, effort_ref, tf, tv)
                    })
                    .await;
            }
        }
    }
}

/// Processes one `DriverCommand` for the unified ACP actor. Returns `false` if the actor loop
/// should break and exit.
async fn handle_acp_driver_command(state: &mut AcpActorState, cmd: DriverCommand) -> bool {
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
            if !state
                .core
                .check_send_prompt_entry(message_id.as_deref(), delivery_receipt.as_ref())
            {
                return true;
            }
            let mut has_active_turn =
                state.active_prompt_rpc_key.is_some() || state.active_turn_id.is_some();
            if !has_active_turn
                && state.core.uncertain_prompts.has_new_turn()
                && !state
                    .core
                    .uncertain_prompts
                    .contains_message_id(message_id.as_deref())
            {
                match state.core.resolve_pre_send_uncertain(&state.shim).await {
                    UncertainPreSendResolution::Clear => {}
                    UncertainPreSendResolution::PromoteDeliveredAndQueue(u) => {
                        let cur_seq = state.seg_state.current_frame_seq;
                        state.promote_uncertain_prompt(u, cur_seq, false).await;
                        has_active_turn = true;
                    }
                    UncertainPreSendResolution::StillInFlightQueueBehind { blocking_turn_id } => {
                        let priority = deferred_priority_for(behavior, origin);
                        state
                            .core
                            .enqueue_prompt(
                                &state.evt_tx,
                                priority,
                                QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id,
                                },
                                Some(blocking_turn_id),
                                delivery_receipt.as_ref(),
                                true,
                            )
                            .await;
                        return true;
                    }
                }
            }

            let priority = deferred_priority_for(behavior, origin);
            let will_dispatch_immediately = !has_active_turn
                && (state.pending_perms.is_empty()
                    || matches!(behavior, ActiveTurnBehavior::Interrupt));
            if !will_dispatch_immediately {
                state.core.seen_prompt_ids.record(message_id.as_deref());
                if let Some(ref receipt) = delivery_receipt {
                    receipt.acknowledge_deferred_in_queue(message_id.clone(), priority);
                }
            }
            if has_active_turn || !state.pending_perms.is_empty() {
                let blocking_tid = state.active_turn_id.clone();
                if matches!(behavior, ActiveTurnBehavior::Interrupt) {
                    state.seg_state.finalize_all_messages(&state.evt_tx).await;
                    state.cancel_pending_perms().await;
                    if has_active_turn {
                        state.user_interrupted = true;
                        state.cancelling_active_turn = true;
                        state.cancel_deadline =
                            Some(tokio::time::Instant::now() + Duration::from_secs(10));
                        if !state.send_session_cancel().await {
                            emit_prompt_delivery(
                                &state.evt_tx,
                                &turn_id,
                                &message_ids,
                                AgentMessageDeliveryStatus::Dropped,
                                None,
                            )
                            .await;
                            state.drop_all_and_unexpected_exit().await;
                            return false;
                        }
                        state
                            .core
                            .enqueue_prompt(
                                &state.evt_tx,
                                priority,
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
                    // Orphaned pending permission with no active turn: fall through to dispatch.
                } else {
                    // ACP servers lack native non-destructive mid-turn steer; degrade `Steer`
                    // safely to non-destructive FIFO queueing (human steers drain ahead of regular).
                    state
                        .core
                        .enqueue_prompt(
                            &state.evt_tx,
                            priority,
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
            }

            state.user_interrupted = false;
            state.cancelling_active_turn = false;
            state.cancel_deadline = None;
            state.unsolicited_finalize_deadline = None;
            state.seg_state.finalize_all_messages(&state.evt_tx).await;
            let effective_prompt = state.prepare_effective_prompt(prompt);
            let reused_rpc_id = message_id
                .as_deref()
                .and_then(|mid| state.core.uncertain_prompts.take_by_message_id(mid))
                .and_then(|u| u.rpc_u64)
                .and_then(|n| i64::try_from(n).ok());
            let mut attempted_rpc_id: Option<i64> = None;
            state.core.active_turn_message_ids = message_ids.clone();
            state.last_dispatched_prompt = Some(QueuedDriverPrompt {
                turn_id: turn_id.clone(),
                prompt: effective_prompt.clone(),
                message_ids,
                message_id: message_id.clone(),
            });
            if let Err(err) = dispatch_acp_prompt_inner(
                &state.shim,
                &state.session_id,
                state.cfg.attachments_dir.as_deref(),
                state.prompt_media_caps,
                &mut state.next_rpc_id,
                &mut state.core.rpc_registry,
                &mut state.active_turn_id,
                &mut state.active_prompt_rpc_key,
                &mut state.seg_state,
                &state.evt_tx,
                turn_id.clone(),
                effective_prompt.clone(),
                message_id.clone(),
                None,
                delivery_receipt.as_ref(),
                reused_rpc_id,
                Some(&mut attempted_rpc_id),
            )
            .await
            {
                let dropped = std::mem::take(&mut state.core.active_turn_message_ids);
                state.last_dispatched_prompt = None;
                if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                    state
                        .core
                        .uncertain_prompts
                        .record(UncertainPromptDispatch {
                            turn_id: turn_id.clone(),
                            message_id: message_id.clone(),
                            prompt: effective_prompt,
                            message_ids: dropped.clone(),
                            rpc_key: attempted_rpc_id.map(|id| RpcId::Num(id).as_key()),
                            rpc_u64: attempted_rpc_id.and_then(|id| u64::try_from(id).ok()),
                            is_mid_turn_inject: false,
                            codex_next_had_plan_collab: false,
                        });
                }
                if let Some(ref receipt) = delivery_receipt {
                    crate::driver::reject_prompt_receipt_for_shim_err(receipt, &err);
                }
                if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                    emit_prompt_delivery(
                        &state.evt_tx,
                        &turn_id,
                        &dropped,
                        AgentMessageDeliveryStatus::Dropped,
                        None,
                    )
                    .await;
                    state.core.drop_queued_prompts(&state.evt_tx).await;
                    state.finalize_and_emit_unexpected_exit().await;
                    return false;
                }
                return true;
            }
            state.core.seen_prompt_ids.record(message_id.as_deref());
            state.turn_usage = AcpTurnUsageAccumulator::default();
            emit_prompt_delivery(
                &state.evt_tx,
                &turn_id,
                &state.core.active_turn_message_ids,
                AgentMessageDeliveryStatus::Dispatched,
                None,
            )
            .await;
        }
        DriverCommand::Interrupt => {
            state.core.uncertain_prompts.clear();
            state.core.drop_queued_prompts(&state.evt_tx).await;
            state.seg_state.finalize_all_messages(&state.evt_tx).await;
            let had_active =
                state.active_prompt_rpc_key.is_some() || state.active_turn_id.is_some();
            state.user_interrupted = had_active;
            state.cancelling_active_turn = had_active;
            if had_active {
                state.cancel_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(10));
            }
            state.cancel_pending_perms().await;
            if !state.send_session_cancel().await {
                if let Some(ref tid) = state.active_turn_id {
                    let active_ids = std::mem::take(&mut state.core.active_turn_message_ids);
                    emit_prompt_delivery(
                        &state.evt_tx,
                        tid,
                        &active_ids,
                        AgentMessageDeliveryStatus::Dropped,
                        None,
                    )
                    .await;
                }
                state.finalize_and_emit_unexpected_exit().await;
                return false;
            }
        }
        DriverCommand::InterruptAndDrainQueue => {
            state.seg_state.finalize_all_messages(&state.evt_tx).await;
            state.cancel_pending_perms().await;
            let had_active =
                state.active_prompt_rpc_key.is_some() || state.active_turn_id.is_some();
            if had_active {
                state.user_interrupted = true;
                state.cancelling_active_turn = true;
                state.cancel_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(10));
                if !state.send_session_cancel().await {
                    state.drop_all_and_unexpected_exit().await;
                    return false;
                }
            } else if let Some(next_q) = state.core.pop_next_queued_prompt()
                && matches!(
                    state.dispatch_queued_prompt(next_q, true).await,
                    QueuedDispatchOutcome::FatalExit
                )
            {
                return false;
            }
        }
        DriverCommand::SetMode {
            mode: new_mode,
            ack,
        } => {
            state
                .start_runtime_settings(Some(new_mode), None, None, ack)
                .await;
        }
        DriverCommand::SetConfig {
            model,
            effort,
            fast_mode: _,
            ack,
        } => {
            state.start_runtime_settings(None, model, effort, ack).await;
        }
        DriverCommand::UpdateSettings {
            mode: new_mode,
            model,
            effort,
            fast_mode: _,
            ack,
        } => {
            state
                .start_runtime_settings(new_mode, model, effort, ack)
                .await;
        }
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            delivery_receipt,
        } => {
            if let Some(p) = state.pending_perms.remove(&request_id) {
                let outcome = p.perm_options.outcome_for_decision(decision.as_str());
                let resp = json!({
                    "jsonrpc": "2.0",
                    "id": p.rpc_id,
                    "result": { "outcome": outcome }
                })
                .to_string();
                let require_ack = delivery_receipt.is_some();
                if let Err(err) = crate::driver::write_permission_response_to_shim(
                    &state.shim,
                    &request_id,
                    decision.as_str(),
                    resp,
                    require_ack,
                )
                .await
                {
                    state.pending_perms.insert(request_id.clone(), p);
                    if let Some(receipt) = delivery_receipt {
                        receipt.confirm_err(format!(
                            "failed to write ACP permission response to child stdin: {err}"
                        ));
                    }
                } else {
                    state.pending_perm_order.retain(|id| id != &request_id);
                    let rpc_id_json =
                        serde_json::to_string(&p.rpc_id).unwrap_or_else(|_| "null".to_string());
                    state.core.resolved_perms.record(
                        rpc_id_json,
                        p.source_shim_seq,
                        request_id.clone(),
                    );
                    if let Some(receipt) = delivery_receipt {
                        receipt.confirm_ok();
                    }
                    emit_post_permission_status(
                        &state.pending_perms,
                        &mut state.pending_perm_order,
                        &state.active_turn_id,
                        &state.evt_tx,
                    )
                    .await;
                }
            } else if let Some(receipt) = delivery_receipt {
                receipt.confirm_err(format!(
                    "permission request `{request_id}` not found in attached ACP driver"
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
            let perm = state.pending_perms.remove(&request_id);
            if perm.is_some() {
                state.pending_perm_order.retain(|id| id != &request_id);
            }
            let has_edits = edited_plan_markdown
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty());
            let compute_outcome = |p: &PendingAcpPerm| -> Value {
                match action {
                    orbit_protocol::PlanApprovalAction::ApproveAndBuild if !has_edits => {
                        p.perm_options.outcome_for_decision("allow")
                    }
                    _ => p.perm_options.deny_outcome(),
                }
            };
            let provider_label = state.dialect.control_provider_label().to_string();

            if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild) {
                if let Some(wire_mode) = crate::resolve_acp_transition_wire_mode_id(
                    &SessionMode::Plan,
                    &target_mode,
                    &state.available_modes,
                ) {
                    let rpc_key = match send_runtime_acp_control_rpc(
                        &state.shim,
                        &mut state.next_rpc_id,
                        &mut state.core.rpc_registry,
                        "session/set_mode",
                        json!({
                            "sessionId": state.session_id,
                            "modeId": wire_mode
                        }),
                    )
                    .await
                    {
                        Ok(key) => key,
                        Err(err) => {
                            if let Some(p) = perm {
                                state.pending_perms.insert(request_id.clone(), p);
                                state.pending_perm_order.push_back(request_id);
                            }
                            let msg = format!(
                                "Failed to send {provider_label} plan-approval session/set_mode: {err}"
                            );
                            let _ = state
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
                    state.pending_plan_mode_switches.insert(
                        rpc_key,
                        PendingAcpPlanModeSwitch {
                            request_id,
                            target_mode,
                            previous_mode: state.mode.clone(),
                            deferred_perm,
                            delivery_receipt,
                        },
                    );
                    return true;
                } else if !state.available_modes.is_empty() {
                    if let Some(p) = perm {
                        state.pending_perms.insert(request_id.clone(), p);
                        state.pending_perm_order.push_back(request_id);
                    }
                    let msg = format!(
                        "{provider_label} does not advertise a compatible native mode to exit Plan into `{target_mode:?}`; keeping plan approval pending"
                    );
                    let _ = state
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
                state.mode = target_mode;
            }

            if let Some(p) = perm {
                let outcome = compute_outcome(&p);
                let resp = json!({
                    "jsonrpc": "2.0",
                    "id": p.rpc_id,
                    "result": { "outcome": outcome }
                })
                .to_string();
                if state.shim.write_stdin_line(resp).await.is_err() {
                    if let Some(r) = delivery_receipt {
                        r.confirm_err(format!(
                            "{provider_label} shim stdin closed while sending plan approval"
                        ));
                    }
                    state.finalize_and_emit_unexpected_exit().await;
                    return false;
                }
                if let Some(r) = delivery_receipt {
                    r.confirm_ok();
                }
                emit_post_permission_status(
                    &state.pending_perms,
                    &mut state.pending_perm_order,
                    &state.active_turn_id,
                    &state.evt_tx,
                )
                .await;
            } else if let Some(r) = delivery_receipt {
                r.confirm_ok();
            }
        }
        DriverCommand::AnswerQuestion {
            request_id,
            answers,
        } => {
            if let Some(p) = state.pending_perms.remove(&request_id)
                && p.is_question
            {
                state.pending_perm_order.retain(|id| id != &request_id);
                let mut answers_map = serde_json::Map::new();
                for (idx, q) in p.raw_questions.iter().enumerate() {
                    let joined = answers.get(idx).map(|v| v.join(", ")).unwrap_or_default();
                    answers_map.insert(q.question.clone(), Value::String(joined));
                }
                let resp = json!({
                    "jsonrpc": "2.0",
                    "id": p.rpc_id,
                    "result": {
                        "outcome": {
                            "outcome": "selected",
                            "optionId": p.perm_options.question_option_id(),
                            "updatedInput": { "answers": answers_map }
                        }
                    }
                })
                .to_string();
                if state.shim.write_stdin_line(resp).await.is_err() {
                    state.finalize_and_emit_unexpected_exit().await;
                    return false;
                }
                emit_post_permission_status(
                    &state.pending_perms,
                    &mut state.pending_perm_order,
                    &state.active_turn_id,
                    &state.evt_tx,
                )
                .await;
            }
        }
        DriverCommand::ConfirmUncertainPrompt {
            turn_id,
            message_id,
            dispatched_after_seq,
            receipt,
        } => {
            match state
                .core
                .begin_confirm_uncertain_prompt(
                    &state.shim,
                    &state.evt_tx,
                    &turn_id,
                    &message_id,
                    dispatched_after_seq,
                    state.active_turn_id.as_deref(),
                    receipt,
                )
                .await
            {
                ConfirmUncertainStep::Done => {}
                ConfirmUncertainStep::FatalExit => return false,
                ConfirmUncertainStep::PromoteAndFinish { dispatch, receipt } => {
                    let cur_seq = state.seg_state.current_frame_seq;
                    state
                        .promote_uncertain_prompt(dispatch, cur_seq, false)
                        .await;
                    if !state
                        .core
                        .finish_confirm_uncertain_prompt(receipt, &state.evt_tx)
                        .await
                    {
                        return false;
                    }
                }
            }
        }
        DriverCommand::QueryWriteStatus { keys, receipt } => {
            handle_query_write_status(&state.shim, &keys, receipt).await;
        }
        DriverCommand::Shutdown => {
            if state.supports_session_close && !state.session_id.is_empty() {
                let close_id = state.next_rpc_id;
                state.next_rpc_id += 1;
                let close_req = json!({
                    "jsonrpc": "2.0",
                    "id": close_id,
                    "method": "session/close",
                    "params": { "sessionId": state.session_id }
                })
                .to_string();
                if state.shim.write_stdin_line(close_req).await.is_ok() {
                    let close_key = RpcId::Num(close_id).as_key();
                    let deadline = tokio::time::Instant::now() + Duration::from_millis(500);
                    while tokio::time::Instant::now() < deadline {
                        let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
                        match tokio::time::timeout(rem, state.shim.rx.recv()).await {
                            Ok(Some(ShimFrame::StdoutLine { line, .. })) => {
                                if let Ok(v) = serde_json::from_str::<Value>(&line)
                                    && v.get("method").is_none()
                                    && let Ok(rid) =
                                        serde_json::from_value::<RpcId>(v["id"].clone())
                                    && rid.as_key() == close_key
                                {
                                    break;
                                }
                            }
                            Ok(Some(ShimFrame::Exited { .. })) | Ok(None) | Err(_) => break,
                            Ok(Some(_)) => {}
                        }
                    }
                }
            }
            let _ = state.shim.kill().await;
            return false;
        }
    }
    true
}

/// Processes one replay/ring/live shim frame step for the unified ACP actor. Returns `false` if
/// the actor loop should break and exit.
async fn handle_acp_shim_step(
    state: &mut AcpActorState,
    raw_maybe_frame: Option<ShimFrame>,
    reattach_ready_before_rx: bool,
) -> bool {
    let maybe_frame = match state
        .core
        .resolve_next_shim_frame(
            &state.shim,
            reattach_ready_before_rx,
            raw_maybe_frame,
            &state.evt_tx,
        )
        .await
    {
        NextShimFrameAction::Frame(f) => Some(f),
        NextShimFrameAction::Skip => return true,
        NextShimFrameAction::Eof => None,
        NextShimFrameAction::FatalFailClosed => return false,
    };

    let Some(frame) = maybe_frame else {
        match state.core.step_eof_pending_attribution(&state.shim).await {
            EofAttributionStep::ContinueReplay { promote } => {
                if let Some(u) = promote {
                    state.promote_uncertain_prompt(u, None, false).await;
                }
                return true;
            }
            EofAttributionStep::ProceedExit {
                promote_before_drop,
            } => {
                if let Some(u) = promote_before_drop {
                    state.promote_uncertain_prompt(u, None, false).await;
                }
                state.drop_all_and_unexpected_exit().await;
                return false;
            }
        }
    };

    let frame = match state
        .core
        .step_frame_pending_attribution(&state.shim, frame, &state.evt_tx)
        .await
    {
        FrameAttributionStep::Proceed(f) => f,
        FrameAttributionStep::HandledContinue => return true,
        FrameAttributionStep::FatalExit => return false,
        FrameAttributionStep::PromoteAndDrain { dispatch, frame } => {
            let fseq = frame.seq();
            state.promote_uncertain_prompt(dispatch, fseq, false).await;
            return state
                .core
                .drain_pending_attribution("frame", Some(frame), None, &state.evt_tx)
                .await;
        }
    };

    let frame_seq = frame.seq();
    if !matches!(frame, ShimFrame::StdoutLine { .. }) {
        state.seg_state.current_frame_seq = frame_seq;
        state
            .core
            .begin_frame_boundary(frame_seq, &state.evt_tx)
            .await;
    }

    match frame {
        ShimFrame::StdoutLine { line, .. } => handle_acp_stdout_line(state, line, frame_seq).await,
        ShimFrame::Exited { code } => {
            crate::driver::fail_control_ops_on_exit(
                code,
                &mut state.core.rpc_registry,
                &mut state.pending_control_batches,
                &state.core.failed_control_settlements,
                state.core.pending_frame_boundary,
            )
            .await;
            state
                .core
                .drop_all_pending_and_active_prompts(state.active_turn_id.as_deref(), &state.evt_tx)
                .await;
            state.seg_state.finalize_all_messages(&state.evt_tx).await;
            if code != Some(0) {
                warn!(
                    agent_id = %state.cfg.agent_id,
                    provider = %state.dialect.log_id(),
                    exit_code = ?code,
                    "ACP shim process exited"
                );
            }
            let _ = state.evt_tx.send(DriverEvent::Exited { code }).await;
            state.core.flush_frame_boundary_if_safe(&state.evt_tx).await;
            false
        }
        _ => true,
    }
}

async fn handle_acp_stdout_line(
    state: &mut AcpActorState,
    mut line: String,
    frame_seq: Option<u64>,
) -> bool {
    let parsed_pre = serde_json::from_str::<Value>(&line).ok();
    if state.active_turn_id.is_none()
        && state.active_prompt_rpc_key.is_none()
        && state.core.uncertain_prompts.has_new_turn()
        && let Some(ref val_pre) = parsed_pre
    {
        let has_id_pre = val_pre.get("id").filter(|v| !v.is_null()).is_some();
        let method_pre = val_pre.get("method").and_then(Value::as_str);
        let needs_frame_attr = (!has_id_pre
            && method_pre == Some("session/update")
            && !state.cancelling_active_turn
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
                        !state.core.uncertain_prompts.contains_rpc_key(&rid.as_key())
                    }));
        if needs_frame_attr {
            match state
                .core
                .resolve_frame_uncertain_prompt(&state.shim, &state.evt_tx, frame_seq, line)
                .await
            {
                FrameUncertainStep::DeferredContinue => return true,
                FrameUncertainStep::FatalExit => return false,
                FrameUncertainStep::Promote {
                    dispatch,
                    line: restored,
                } => {
                    line = restored;
                    state
                        .promote_uncertain_prompt(dispatch, frame_seq, false)
                        .await;
                }
                FrameUncertainStep::Proceed(restored) => {
                    line = restored;
                }
            }
        }
    }
    let _ = line;

    state.seg_state.current_frame_seq = frame_seq;
    state
        .core
        .begin_frame_boundary(frame_seq, &state.evt_tx)
        .await;

    if let Some(switched) = state.core.reattach_router.take_turn_for_frame(
        state.core.pending_frame_boundary,
        state.active_turn_id.as_deref(),
    ) {
        let already = switched.prompt;
        if switched.historical_recovery {
            if !state.core.active_turn_is_historical_recovery
                && let Some(live_tid) = state.active_turn_id.take()
            {
                state.suspended_live_turn = Some(SuspendedAcpLiveTurn {
                    turn_id: live_tid,
                    message_ids: std::mem::take(&mut state.core.active_turn_message_ids),
                    reattached_turn_in_flight: state.reattached_turn_in_flight,
                    active_prompt_rpc_key: state.active_prompt_rpc_key.take(),
                    seg_state: std::mem::take(&mut state.seg_state),
                    turn_usage: std::mem::take(&mut state.turn_usage),
                });
            } else {
                if let Some(prev_tid) = state.active_turn_id.as_ref() {
                    state
                        .core
                        .historical_turn_steps
                        .insert(prev_tid.clone(), state.seg_state.step_seq);
                }
                state.seg_state.finalize_all_messages(&state.evt_tx).await;
            }
            state.reattached_turn_in_flight = true;
            state.core.active_turn_is_historical_recovery = true;
            state.active_turn_id = Some(already.turn_id.clone());
            state.active_prompt_rpc_key = state
                .core
                .rpc_registry
                .prompt_rpc_for_turn(&already.turn_id);
            state.core.active_turn_message_ids = already.message_ids;
            let step_seq = state
                .core
                .historical_turn_steps
                .get(&already.turn_id)
                .copied()
                .unwrap_or(0);
            state
                .seg_state
                .reset_for_turn_with_step(&already.turn_id, step_seq);
            state.seg_state.hydrate_turn_open_segments(
                state.dialect.slug(),
                &already.turn_id,
                state.core.boot_seq,
                &mut state.core.historical_open_segments,
            );
            state.seg_state.current_frame_seq = state.core.pending_frame_boundary;
            emit_turn_activated(&state.evt_tx, &already.turn_id, already.message_id).await;
        } else {
            if state.core.active_turn_is_historical_recovery {
                if let Some(prev_tid) = state.active_turn_id.as_ref() {
                    state
                        .core
                        .historical_turn_steps
                        .insert(prev_tid.clone(), state.seg_state.step_seq);
                }
                state.seg_state.finalize_all_messages(&state.evt_tx).await;
            } else if state.active_turn_id.as_deref() != Some(already.turn_id.as_str()) {
                state.seg_state.finalize_all_messages(&state.evt_tx).await;
            }
            state
                .activate_already_dispatched_turn(already, state.core.pending_frame_boundary)
                .await;
        }
    }

    let Some(val) = parsed_pre else {
        return true;
    };
    let has_id = val.get("id").filter(|v| !v.is_null()).is_some();
    let method = val.get("method").and_then(Value::as_str);

    if has_id && method.is_none() {
        return handle_acp_jsonrpc_response(state, &val).await;
    }

    if !has_id && method == Some("session/update") {
        if !state.cancelling_active_turn
            && let Some(update) = val.pointer("/params/update")
        {
            handle_acp_usage_session_update(
                update,
                &mut state.turn_usage,
                state.current_model.as_deref(),
                state.core.active_turn_is_historical_recovery,
                &state.evt_tx,
            )
            .await;
            handle_acp_session_update(
                state.dialect.slug(),
                state.dialect.is_generic_acp(),
                update,
                &mut state.mode,
                &mut state.config_options,
                &mut state.seg_state,
                &mut state.core.tool_cache,
                &mut state.tool_raw_cache,
                &state.evt_tx,
            )
            .await;
            if state.active_turn_id.is_none()
                && !state.reattached_turn_in_flight
                && !state.seg_state.msg_accum.is_empty()
            {
                state.unsolicited_finalize_deadline =
                    Some(tokio::time::Instant::now() + Duration::from_millis(1500));
            }
        }
        return true;
    }

    if has_id && method == Some("session/request_permission") {
        handle_acp_permission_request(
            state.dialect.perm_id_prefix(),
            &val,
            &state.mode,
            &state.cfg.cwd,
            state.cfg.attachments_dir.as_deref(),
            &state.active_turn_id,
            state.core.pending_frame_boundary,
            &state.shim,
            &state.tool_raw_cache,
            &mut state.pending_perms,
            &mut state.pending_perm_order,
            &state.core.resolved_perms,
            &state.evt_tx,
        )
        .await;
        return true;
    }

    if has_id
        && let Some(unknown_method) = method
        && let Some(id_val) = val.get("id").filter(|v| !v.is_null())
    {
        let params = val.get("params").unwrap_or(&Value::Null);
        match state
            .acp_cb_host
            .handle_request(id_val, unknown_method, params)
            .await
        {
            crate::acp_callbacks::AcpCallbackOutcome::Reply(resp) => {
                if state.shim.write_stdin_line(resp).await.is_err() {
                    state.finalize_and_emit_unexpected_exit().await;
                    return false;
                }
            }
            crate::acp_callbacks::AcpCallbackOutcome::Deferred => {}
            crate::acp_callbacks::AcpCallbackOutcome::Unsupported => {
                debug!(
                    agent_id = %state.cfg.agent_id,
                    provider = %state.dialect.log_id(),
                    method = %unknown_method,
                    "Replying -32601 to unsupported ACP server->client RPC"
                );
                reply_method_not_found(&state.shim, id_val, unknown_method).await;
            }
        }
    }

    true
}

async fn handle_acp_jsonrpc_response(state: &mut AcpActorState, val: &Value) -> bool {
    let Ok(rid) = serde_json::from_value::<RpcId>(val["id"].clone()) else {
        return true;
    };
    let key = rid.as_key();
    let has_prompt_stop_reason = val.pointer("/result/stopReason").is_some();

    if !has_prompt_stop_reason
        && let Some(pending_switch) = state.pending_plan_mode_switches.remove(&key)
    {
        state.core.rpc_registry.remove_control_rpc_local(&key);
        state
            .core
            .rpc_registry
            .mark_rpc_resolved(&key, state.core.pending_frame_boundary)
            .await;
        if let Some(err_obj) = val.get("error").filter(|v| !v.is_null()) {
            let err_msg = err_obj
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("session/set_mode failed");
            state.mode = pending_switch.previous_mode;
            if let Some((p, _)) = pending_switch.deferred_perm {
                state
                    .pending_perms
                    .insert(pending_switch.request_id.clone(), p);
                state
                    .pending_perm_order
                    .push_back(pending_switch.request_id);
            }
            let full_err =
                format!("Failed to switch session mode before approving plan: {err_msg}");
            let _ = state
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
            state.mode = pending_switch.target_mode;
            if let Some((p, outcome)) = pending_switch.deferred_perm {
                let resp = json!({
                    "jsonrpc": "2.0",
                    "id": p.rpc_id,
                    "result": { "outcome": outcome }
                })
                .to_string();
                if state.shim.write_stdin_line(resp).await.is_err() {
                    drop(pending_switch.delivery_receipt);
                    state.finalize_and_emit_unexpected_exit().await;
                    return false;
                }
                if let Some(r) = pending_switch.delivery_receipt {
                    r.confirm_ok();
                }
                emit_post_permission_status(
                    &state.pending_perms,
                    &mut state.pending_perm_order,
                    &state.active_turn_id,
                    &state.evt_tx,
                )
                .await;
            } else if let Some(r) = pending_switch.delivery_receipt {
                r.confirm_ok();
            }
        }
        return true;
    }

    if !has_prompt_stop_reason && let Some(batch) = state.pending_control_batches.remove(&key) {
        let response_error = val.get("error").filter(|v| !v.is_null()).map(|err_val| {
            crate::driver::format_jsonrpc_control_error(&batch.current.method, err_val)
        });
        if response_error.is_none()
            && let Some(result_val) = val.get("result")
        {
            let updated_cfg = parse_config_options(result_val);
            if !updated_cfg.is_empty() {
                state.config_options = updated_cfg;
            }
        }
        let provider_label = state.dialect.control_provider_label().to_string();
        let mode_ref = &mut state.mode;
        let model_ref = &mut state.current_model;
        let effort_ref = &mut state.active_effort;
        let res = settle_online_control_batch(
            &provider_label,
            &state.shim,
            &state.evt_tx,
            &mut state.core.rpc_registry,
            &mut state.pending_control_batches,
            &mut state.core.failed_control_settlements,
            &mut state.core.pending_frame_boundary,
            batch,
            response_error,
            true,
            |effect, applied_to_agent, applied| {
                if !applied_to_agent {
                    return None;
                }
                match effect {
                    AcpSettingEffect::Mode(md) => {
                        *mode_ref = md.clone();
                        applied.mode = Some(md.clone());
                        Some(md)
                    }
                    AcpSettingEffect::Model(m) => {
                        *model_ref = Some(m.clone());
                        applied.model = Some(m);
                        None
                    }
                    AcpSettingEffect::Effort(eff) => {
                        *effort_ref = Some(eff);
                        applied.effort = Some(eff);
                        None
                    }
                }
            },
        )
        .await;
        if let Some((Some(md), _)) = res.completed_local_only {
            state.mode = md;
        }
        return true;
    }

    if !has_prompt_stop_reason && state.core.rpc_registry.has_control_rpc(&key) {
        let response_error = val
            .get("error")
            .filter(|v| !v.is_null())
            .map(|err_val| crate::driver::format_jsonrpc_control_error("control_rpc", err_val));
        let can_resume_now = state.core.can_resume_control_now();
        let mode_ref = &mut state.mode;
        let model_ref = &mut state.current_model;
        let effort_ref = &mut state.active_effort;
        settle_detached_control_rpc(
            &state.shim,
            &state.evt_tx,
            &mut state.core.rpc_registry,
            &mut state.core.failed_control_settlements,
            &mut state.core.pending_frame_boundary,
            can_resume_now,
            &key,
            response_error,
            |tf, tv| apply_settled_acp_field(mode_ref, model_ref, effort_ref, tf, tv),
        )
        .await;
        return true;
    }

    if state.active_prompt_rpc_key.is_none()
        && state.active_turn_id.is_none()
        && let Some(u) = state.core.uncertain_prompts.take_by_rpc_key(&key)
    {
        let cur_seq = state.core.pending_frame_boundary;
        state.promote_uncertain_prompt(u, cur_seq, true).await;
    }

    // R34-01: Execute the exact shared JSON-RPC response ownership classifier across online and
    // cold-reattach paths. NEVER let a non-prompt control RPC error or an unattributed `id+error`
    // response prematurely terminate the active prompt!
    let is_target_prompt_completion = (state.active_prompt_rpc_key.is_some()
        || state.reattached_turn_in_flight)
        && matches!(
            state.core.rpc_registry.classify_response(
                val,
                &key,
                state.active_prompt_rpc_key.as_deref()
            ),
            crate::driver::AcpRpcResponseMatch::TargetPromptCompletion
        );
    if !is_target_prompt_completion {
        return true;
    }

    state
        .core
        .rpc_registry
        .mark_rpc_resolved(&key, state.core.pending_frame_boundary)
        .await;
    state.reattached_turn_in_flight = false;
    state.cancelling_active_turn = false;
    state.cancel_deadline = None;
    state.active_prompt_rpc_key = None;
    if !state.core.active_turn_is_historical_recovery {
        state.pending_perms.clear();
        state.pending_perm_order.clear();
        state.pending_plan_mode_switches.clear();
    } else if let Some(ref tid) = state.active_turn_id {
        state
            .core
            .historical_turn_steps
            .insert(tid.clone(), state.seg_state.step_seq);
    }
    state.seg_state.finalize_all_messages(&state.evt_tx).await;
    let finished_turn_id = state.active_turn_id.take();

    // Transparent missing-session recovery if `session/prompt` reports an evicted session.
    if let Some(err_obj) = val.get("error").filter(|v| !v.is_null()) {
        let err_msg = err_obj.get("message").and_then(Value::as_str).unwrap_or("");
        if !state.recovered_missing_session
            && is_missing_session_error(state.dialect.provider_kind(), err_msg)
            && let Some(failed_q) = state.last_dispatched_prompt.take()
        {
            state.recovered_missing_session = true;
            if let Ok(fresh) = open_acp_session(
                &state.dialect,
                &state.cfg,
                &mut state.shim,
                &mut state.next_rpc_id,
                &mut state.core.rpc_registry,
                &mut state.pending_rpcs,
                None,
                state.current_model.as_deref(),
                state.active_effort,
                &state.mode,
            )
            .await
            {
                state.session_id = fresh.session_id;
                state.current_model = fresh.current_model;
                state.available_modes = fresh.available_modes;
                state.config_options = fresh.config_options;
                state.has_native_models_object = fresh.has_native_models_object;
                let _ = state
                    .evt_tx
                    .send(DriverEvent::SessionInitialized {
                        persistence_ref: state.session_id.clone(),
                        model: state.current_model.clone(),
                    })
                    .await;
                let _ = state
                    .evt_tx
                    .send(DriverEvent::Notice {
                        level: "info".into(),
                        message: format!(
                            "Previous {} session expired; started a fresh session with conversation context.",
                            state.dialect.display_name()
                        ),
                    })
                    .await;
                let recovered_prompt =
                    prepend_handoff_context(state.pending_handoff_context.take(), &failed_q.prompt);
                state.last_dispatched_prompt = Some(QueuedDriverPrompt {
                    turn_id: failed_q.turn_id.clone(),
                    prompt: recovered_prompt.clone(),
                    message_ids: failed_q.message_ids,
                    message_id: failed_q.message_id,
                });
                if dispatch_acp_prompt(
                    &state.shim,
                    &state.session_id,
                    state.cfg.attachments_dir.as_deref(),
                    state.prompt_media_caps,
                    &mut state.next_rpc_id,
                    &mut state.core.rpc_registry,
                    &mut state.active_turn_id,
                    &mut state.active_prompt_rpc_key,
                    &mut state.seg_state,
                    &state.evt_tx,
                    failed_q.turn_id.clone(),
                    recovered_prompt,
                    None,
                    None,
                )
                .await
                .is_err()
                {
                    let dropped = std::mem::take(&mut state.core.active_turn_message_ids);
                    emit_prompt_delivery(
                        &state.evt_tx,
                        &failed_q.turn_id,
                        &dropped,
                        AgentMessageDeliveryStatus::Dropped,
                        None,
                    )
                    .await;
                    state.core.drop_queued_prompts(&state.evt_tx).await;
                    state.finalize_and_emit_unexpected_exit().await;
                    return false;
                }
                return true;
            }
        }
    }

    state.last_dispatched_prompt = None;
    let settled_usage = std::mem::take(&mut state.turn_usage);
    if !state.core.active_turn_is_historical_recovery
        && val.get("error").filter(|v| !v.is_null()).is_none()
    {
        if let Some(parsed) = val.pointer("/result/usage").and_then(parse_acp_usage_value) {
            let _ = state
                .evt_tx
                .send(DriverEvent::TurnUsage {
                    input_tokens: parsed.input_tokens,
                    output_tokens: parsed.output_tokens,
                    cache_read_tokens: parsed.cache_read_tokens,
                    cache_write_tokens: parsed.cache_write_tokens,
                    // Prefer instantaneous `usage_update.used` over cumulative `/result/usage`
                    // prompt sums so multi-step ACP turns don't inflate context occupancy.
                    last_call_prompt_tokens: settled_usage
                        .last_call_prompt_tokens
                        .or(parsed.last_call_prompt_tokens),
                    context_window_tokens: settled_usage.context_window_tokens,
                    inference_steps: None,
                    last_call_cache_hit_pct: orbit_protocol::compute_cache_hit_pct(
                        parsed.input_tokens,
                        parsed.cache_read_tokens,
                        parsed.cache_write_tokens,
                    ),
                    cache_reset_count: 0,
                    reported_cost_usd: parsed.reported_cost_usd.or(settled_usage.reported_cost_usd),
                    model: settled_usage.model.or_else(|| state.current_model.clone()),
                })
                .await;
        } else if settled_usage.input_tokens > 0
            || settled_usage.output_tokens > 0
            || settled_usage.cache_read_tokens > 0
            || settled_usage.cache_write_tokens > 0
        {
            let _ = state
                .evt_tx
                .send(DriverEvent::TurnUsage {
                    input_tokens: settled_usage.input_tokens,
                    output_tokens: settled_usage.output_tokens,
                    cache_read_tokens: settled_usage.cache_read_tokens,
                    cache_write_tokens: settled_usage.cache_write_tokens,
                    last_call_prompt_tokens: settled_usage.last_call_prompt_tokens,
                    context_window_tokens: settled_usage.context_window_tokens,
                    inference_steps: None,
                    last_call_cache_hit_pct: orbit_protocol::compute_cache_hit_pct(
                        settled_usage.input_tokens,
                        settled_usage.cache_read_tokens,
                        settled_usage.cache_write_tokens,
                    ),
                    cache_reset_count: 0,
                    reported_cost_usd: settled_usage.reported_cost_usd,
                    model: settled_usage.model.or_else(|| state.current_model.clone()),
                })
                .await;
        }
    }
    state
        .core
        .emit_settled_active_turn(finished_turn_id.as_deref(), &state.evt_tx)
        .await;

    let was_historical_recovery =
        std::mem::take(&mut state.core.active_turn_is_historical_recovery);
    let replay_still_pending = state.core.is_replay_still_pending(was_historical_recovery);

    if let Some(already) = state
        .core
        .reattach_router
        .pop_ready_on_turn_end(state.core.pending_frame_boundary)
    {
        state
            .activate_already_dispatched_turn(already, state.core.pending_frame_boundary)
            .await;
    } else if was_historical_recovery
        && !state.core.reattach_router.has_pending_turns()
        && let Some(suspended) = state.suspended_live_turn.take()
    {
        state.user_interrupted = false;
        let fseq = state.core.pending_frame_boundary;
        state.restore_suspended_live_turn(suspended, fseq).await;
    } else if !replay_still_pending && let Some(next_q) = state.core.pop_next_queued_prompt() {
        if matches!(
            state.dispatch_queued_prompt(next_q, false).await,
            QueuedDispatchOutcome::FatalExit
        ) {
            return false;
        }
    } else if was_historical_recovery {
        state.user_interrupted = false;
    } else if let Some(err_obj) = val.get("error").filter(|v| !v.is_null())
        && !state.user_interrupted
    {
        let msg = err_obj
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("ACP turn failed")
            .to_string();
        let _ = state
            .evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                message: msg,
                recoverable: true,
            }))
            .await;
    } else {
        state.user_interrupted = false;
        let _ = state
            .evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }
    true
}
