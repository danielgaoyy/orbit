//! Antigravity ACP session actor loop, shim frame/reattach routing, and command handling.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::Ordering;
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
use crate::agy_watcher::AgyBrainWatcher;
use crate::attachments::AcpPromptMediaCaps;
use crate::driver::{
    ActorDeadline, DeferredPromptPriority, DriverCommand, DriverEvent, NextShimFrameAction,
    PromptOrigin, QueuedDriverPrompt, RpcId, SessionLaunchConfig, ToolCallCache,
    UncertainPromptDispatch, check_reattach_ready_before_rx,
    drain_pending_attribution_or_fail_closed, drop_all_pending_and_active_prompts,
    emit_dropped_queued_prompts, emit_prompt_delivery, emit_shim_frame_boundary,
    emit_turn_activated, emit_turn_running_dispatched, flush_pending_frame_boundary_if_safe,
    has_any_queued_prompt, hydrate_persisted_deferred_prompts_with_settlement,
    pop_next_queued_prompt, push_pending_attribution_or_fail_closed, resolve_next_shim_frame,
    wait_deadline,
};

#[allow(clippy::too_many_arguments)]
async fn promote_uncertain_agy_turn(
    u: UncertainPromptDispatch,
    frame_seq: Option<u64>,
    emit_usage_on_autonomous_end: bool,
    set_current_user_prompt: bool,
    begin_wakeup_tools: bool,
    resolve_rpc_from_registry: bool,
    rpc_registry: &crate::driver::SessionRpcRegistry,
    seen_prompt_ids: &mut crate::driver::PromptMessageIdDeduper,
    autonomous_turn_id: &mut Option<String>,
    autonomous_waiting_source: &mut Option<String>,
    transcript_monitor: &mut AgyTranscriptMonitor,
    replay_filter: &mut PostWakeupAcpReplayFilter,
    cancelling_active_turn: &mut bool,
    turn_was_cancelled: &mut bool,
    cancel_deadline: &mut Option<tokio::time::Instant>,
    active_turn_id: &mut Option<String>,
    reattached_turn_in_flight: &mut bool,
    active_prompt_rpc_key: &mut Option<String>,
    active_turn_message_ids: &mut Vec<String>,
    current_turn_user_prompt: &mut Option<String>,
    last_dispatched_prompt: &mut Option<QueuedDriverPrompt>,
    seg_state: &mut AgyStreamSegmentState,
    last_ask_question_raw: &mut Option<Vec<QuestionItem>>,
    wakeup_tools: &mut WakeupToolRegistry,
    evt_tx: &mpsc::Sender<DriverEvent>,
) -> String {
    let turn_id = u.turn_id.clone();
    seen_prompt_ids.record(u.message_id.as_deref());
    if autonomous_turn_id.take().is_some() {
        transcript_monitor.sync_silent();
        if emit_usage_on_autonomous_end {
            transcript_monitor.emit_pending_usage(evt_tx).await;
        }
    }
    *autonomous_waiting_source = None;
    transcript_monitor.clear_wakeup_idle_settled();
    transcript_monitor.clear_committed_planner_texts();
    transcript_monitor.reset_foreground_settle_state();
    replay_filter.begin_foreground_turn();
    *cancelling_active_turn = false;
    *turn_was_cancelled = false;
    *cancel_deadline = None;
    *active_turn_id = Some(turn_id.clone());
    let resolved_rpc_key = if resolve_rpc_from_registry {
        u.rpc_key
            .or_else(|| rpc_registry.prompt_rpc_for_turn(&turn_id))
    } else {
        u.rpc_key
    };
    *reattached_turn_in_flight = resolved_rpc_key.is_none();
    *active_prompt_rpc_key = resolved_rpc_key;
    *active_turn_message_ids = u.message_ids.clone();
    if set_current_user_prompt {
        *current_turn_user_prompt = Some(u.prompt.clone());
    }
    *last_dispatched_prompt = Some(QueuedDriverPrompt {
        turn_id: turn_id.clone(),
        prompt: u.prompt,
        message_ids: u.message_ids,
        message_id: u.message_id.clone(),
    });
    *seg_state = AgyStreamSegmentState {
        turn_tag: turn_id.clone(),
        current_frame_seq: frame_seq,
        ..AgyStreamSegmentState::default()
    };
    *last_ask_question_raw = None;
    if begin_wakeup_tools {
        wakeup_tools.begin_turn();
    }
    emit_turn_running_dispatched(evt_tx, &turn_id, u.message_id, active_turn_message_ids).await;
    turn_id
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
    mut cfg: SessionLaunchConfig,
    mut shim: orbit_shim::ShimClient,
    is_reattached: bool,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
    ready_tx: Option<tokio::sync::watch::Sender<crate::driver::DriverReadiness>>,
) {
    let mut rpc_registry =
        crate::driver::SessionRpcRegistry::from_session_config(&cfg, &shim, is_reattached);
    let mut next_rpc_id: i64 = rpc_registry.initial_next_rpc_id(is_reattached, 100_000, 1);
    let mut pending_rpcs: HashMap<String, oneshot::Sender<Result<Value, Value>>> = HashMap::new();
    let mut inject_handoff_on_next_prompt = false;
    let mut prompt_media_caps = AcpPromptMediaCaps::antigravity();
    let mut recovered_missing_trajectory = false;
    let mut pending_handoff_context = cfg.fallback_handoff_context.clone();

    let mut deferred_shim_frames: std::collections::VecDeque<ShimFrame> =
        std::collections::VecDeque::new();

    let (
        mut session_id,
        mut available_model_ids,
        mut canonical_base_ids,
        mut active_effort,
        mut current_base_model,
    ) = if is_reattached && let Some(ref sid) = cfg.resume_session_id {
        (
            sid.clone(),
            HashSet::new(),
            HashSet::new(),
            cfg.effort,
            cfg.model.clone(),
        )
    } else {
        // 1. Send `initialize`
        let init_rx = match send_acp_req(
            &shim,
            &mut next_rpc_id,
            &mut rpc_registry,
            &mut pending_rpcs,
            "initialize",
            json!({
                "protocolVersion": 1,
                "clientCapabilities": {
                    "elicitation": { "form": {} }
                },
                "clientInfo": {
                    "name": "orbit",
                    "version": env!("CARGO_PKG_VERSION")
                }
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

        // 2. `session/fork`, `session/load`, or `session/new` with Orbit MCP servers (HTTP first, stdio fallback)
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
            let boot_deferred = if matches!(open_mode, AgySessionOpenMode::New) {
                Some(&mut deferred_shim_frames)
            } else {
                None
            };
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
                    if cfg.resume_session_id.is_none() && cfg.fallback_handoff_context.is_some() {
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

    // Active runtime state
    let mut mode = cfg.mode.clone();
    let mut active_turn_id: Option<String> = if is_reattached {
        cfg.persisted_active_turn_id.clone()
    } else {
        None
    };
    let mut reattached_turn_in_flight = is_reattached
        && (active_turn_id.is_some() || !cfg.persisted_open_assistant_segments.is_empty());
    let mut active_prompt_rpc_key: Option<String> = if is_reattached {
        active_turn_id
            .as_deref()
            .and_then(|tid| rpc_registry.prompt_rpc_for_turn(tid))
    } else {
        None
    };
    let mut pending_fast_mode_rpcs: HashMap<String, bool> = HashMap::new();
    let mut last_dispatched_prompt: Option<QueuedDriverPrompt> = None;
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
                // R22-02: Only activate open segments that were already open at or before the
                // confirmed reattach cursor (`reattach_boot_seq`). Post-cursor open segments
                // belong to replay frames that have not yet arrived (e.g., frame 5 after a
                // failed frame 4 tool_call) and stay deferred until replay reaches them so
                // replaying frame 4 never prematurely finalizes them.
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
    let mut pending_perms: HashMap<String, PendingPerm> = HashMap::new();
    let mut pending_plan_mode_switches: HashMap<String, PendingAgyPlanModeSwitch> = HashMap::new();
    let mut pending_control_batches: HashMap<
        String,
        crate::driver::PendingControlBatch<AgySettingEffect>,
    > = HashMap::new();
    let mut failed_control_settlements: Vec<crate::driver::FailedControlSettlement> = Vec::new();
    let is_offline_replay = cfg.persisted_reattach_state.offline_replay_shim.is_some();
    let mut reattach_control_reconcile =
        crate::driver::ReattachControlReconcileState::new(is_reattached);
    let mut pending_elicits: HashMap<String, PendingElicitation> = HashMap::new();
    let mut pending_gate_order: VecDeque<String> = VecDeque::new();
    let mut pending_human_steers: VecDeque<QueuedDriverPrompt> = VecDeque::new();
    let mut pending_prompts: VecDeque<QueuedDriverPrompt> = VecDeque::new();
    let mut pending_interrupt_replacement: Option<QueuedDriverPrompt> = None;
    let mut superseded_prompt_rpcs: VecDeque<SupersededAgyPrompt> = VecDeque::new();
    let mut concurrently_dispatched_rpc_keys: HashSet<String> = HashSet::new();
    let mut busy_retry_counts: HashMap<String, u32> = HashMap::new();
    let mut active_turn_message_ids: Vec<String> = Vec::new();
    let mut subagent_monitors: HashMap<String, AgySubagentMonitorEntry> = HashMap::new();

    // Post-turn autonomous wakeup (`transcript_full.jsonl`) + first-class background-task tracking
    let agy_data_dir = resolve_agy_data_dir_with_extra_env(&cfg.extra_env);
    let mut transcript_monitor = AgyTranscriptMonitor::from_brain_dir_with_session(
        agy_data_dir.join("brain").join(&session_id),
        &session_id,
    );
    // Skip any historical steps already recorded on disk when attaching/resuming, while:
    // 1. Remembering already-finished background task IDs so shim ring-buffer replay can never
    //    resurrect them,
    // 2. Reconciling stale persisted `Running` background tasks in `orbit.db` in place when the
    //    transcript confirms they already finished (or the shim was not reattached),
    // 3. Re-seeding genuinely still-running background tasks across daemon hot-upgrades so their
    //    canonical `call_id` closes cleanly when they finish later, and
    // 4. Registering historical native subagents so Overview / SubagentsTrack reflect real state.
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
            BgTaskDelta::SubagentMessaged { .. } => {}
            BgTaskDelta::SubagentsCanceled { ids } => {
                cancel_agy_subagent_monitors(ids.as_deref(), &mut subagent_monitors, &evt_tx).await;
            }
            BgTaskDelta::WakeupActivity => {}
            BgTaskDelta::Compacted { .. } => {}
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
                // For ordinary non-daemon long-running commands >24h old with no recent log
                // activity, NEVER forge a fake `Completed` settlement into the timeline/DB
                // (the OS process may still be silently running). Keep tracking it under its
                // canonical call_id so a real future completion still settles it, but set
                // `blocks_bg_wait = false` so it cannot pin the session in `waiting:*` forever.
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
            // Reattach transcript does not contain a start or terminal record for this persisted
            // `Running` task: liveness is unknown, so NEVER forge a `Completed` settlement into
            // the timeline/DB. Preserve non-blocking tracking (`blocks_bg_wait = false`) so the
            // session converges to `Idle` while still settling cleanly if the provider later
            // emits a real terminal event for this task.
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
    let has_blocking_bg = bg_tracker.has_blocking_tasks();
    let mut autonomous_waiting_source: Option<String> = if is_reattached && has_blocking_bg {
        Some(bg_tracker.waiting_source_label())
    } else {
        None
    };
    let mut last_foreground_wait_label: Option<String> = None;
    let mut autonomous_turn_id: Option<String> = if is_reattached && has_blocking_bg {
        let wait_tid = format!("bgwait_{}", uuid::Uuid::new_v4().simple());
        if cfg.persisted_bg_wait || reconciled_stale {
            let label = autonomous_waiting_source
                .clone()
                .unwrap_or_else(|| bg_tracker.waiting_source_label());
            last_foreground_wait_label = Some(label.clone());
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
                    turn_id: wait_tid.clone(),
                    source: label,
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
    let mut autonomous_wakeup_source: Option<String> = None;
    let mut foreground_bg_wait = is_reattached
        && active_turn_id.is_some()
        && (cfg.persisted_bg_wait || reconciled_stale)
        && has_blocking_bg;
    let mut last_acp_update_at: Option<Instant> = None;
    let mut user_interrupted = false;
    let mut turn_was_cancelled = false;
    let mut cancelling_active_turn = false;
    let mut cancel_deadline: Option<tokio::time::Instant> = None;
    let mut pending_cancelled_partial_reply: Option<String> = None;
    let mut pending_interrupted_reply_handoff: Option<String> = None;
    let mut committed_turns: Vec<(String, String)> = Vec::new();
    let mut current_turn_user_prompt: Option<String> = None;
    let mut reset_session_on_cancel = false;
    let mut last_stderr_notice: HashMap<&'static str, Instant> = HashMap::new();
    let mut pending_self_heal: Option<PendingSelfHeal> = None;
    let mut consecutive_self_heals: u32 = 0;
    let mut last_ask_question_raw: Option<Vec<QuestionItem>> = None;
    let mut replay_filter = PostWakeupAcpReplayFilter::default();
    prune_terminal_subagent_monitors_default(&mut subagent_monitors);
    let mut brain_watch = AgyBrainWatcher::global().subscribe(collect_agy_watch_targets(
        &transcript_monitor,
        &subagent_monitors,
    ));
    let mut last_maintenance_poll = Instant::now();
    if !is_reattached || cfg.persisted_initializing {
        let _ = evt_tx
            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
            .await;
    }
    if transcript_monitor.has_unconsumed_growth()
        && run_agy_maintenance_pass(
            &cfg.agent_id,
            &session_id,
            cfg.attachments_dir.as_deref(),
            prompt_media_caps,
            &agy_data_dir,
            &shim,
            &mut next_rpc_id,
            &mut rpc_registry,
            &mut active_turn_id,
            &mut active_prompt_rpc_key,
            &mut reattached_turn_in_flight,
            &mut superseded_prompt_rpcs,
            &mut concurrently_dispatched_rpc_keys,
            &mut busy_retry_counts,
            &mut autonomous_turn_id,
            &mut autonomous_wakeup_source,
            &mut autonomous_waiting_source,
            &mut foreground_bg_wait,
            &mut last_foreground_wait_label,
            &mut last_acp_update_at,
            &mut pending_perms,
            &mut pending_plan_mode_switches,
            &mut pending_elicits,
            &mut pending_gate_order,
            &mut pending_interrupt_replacement,
            &mut pending_human_steers,
            &mut pending_prompts,
            None,
            &mut last_dispatched_prompt,
            &mut inject_handoff_on_next_prompt,
            &mut pending_handoff_context,
            &mut pending_interrupted_reply_handoff,
            &mut active_turn_message_ids,
            &mut transcript_monitor,
            &mut wakeup_tools,
            &mut replay_filter,
            &mut bg_tracker,
            &mut tool_cache,
            &mut subagent_monitors,
            &mut brain_watch,
            &mut seg_state,
            &mut last_ask_question_raw,
            &mut pending_self_heal,
            &mut consecutive_self_heals,
            cancelling_active_turn,
            user_interrupted,
            current_base_model.as_deref(),
            &evt_tx,
        )
        .await
        .is_err()
    {
        return;
    }

    let mut seen_prompt_ids = crate::driver::PromptMessageIdDeduper::default();
    let mut uncertain_prompts = crate::driver::UncertainPromptTracker::default();
    let mut pending_attribution_frames =
        crate::driver::PendingAttributionBuffer::for_session_config(&cfg, &shim, is_reattached);
    if is_reattached {
        for u in &cfg.persisted_reattach_state.in_flight_prompts {
            uncertain_prompts.push(u.clone());
        }
    }
    let mut resolved_perms = crate::driver::ResolvedPermissionTracker::default();
    let mut historical_open_segments: HashMap<String, Vec<crate::driver::PersistedOpenSegment>> =
        cfg.persisted_reattach_state
            .persisted_historical_open_segments
            .clone();
    if is_reattached {
        for p in &cfg.persisted_reattach_state.persisted_pending_permissions {
            if p.resolved {
                resolved_perms.record(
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
    let ack_latest_seq = if is_reattached {
        shim.attach_ack_seq().unwrap_or(0).max(
            cfg.persisted_reattach_state
                .persisted_attribution_dedup_through_seq,
        )
    } else {
        0
    };
    let (boot_seq, _) = crate::driver::resolve_reattach_replay_bounds(
        is_reattached,
        cfg.shim_after_seq,
        cfg.shim_seq_tracker.load(Ordering::Relaxed),
        ack_latest_seq,
    );
    let mut ready_replay_frames = crate::driver::ReplaySpillQueue::default();
    let mut reattach_merger = match crate::driver::ReattachJournalRingMerger::from_reattach_state(
        is_reattached,
        &cfg.persisted_reattach_state.persisted_attribution_journals,
        boot_seq,
        shim.earliest_buffered_seq(),
        shim.attach_ack_seq().unwrap_or(0),
    ) {
        Ok(m) => m.with_required_frame_digests(
            cfg.persisted_reattach_state.required_frame_digests.clone(),
        ),
        Err(err) => {
            tracing::warn!(
                agent_id = %cfg.agent_id,
                error = %err,
                "Antigravity persisted attribution journal failed validation at boot (fail-closed)"
            );
            crate::driver::emit_reattach_merge_failure(
                &evt_tx,
                &err,
                &cfg.persisted_reattach_state.shim_generation_id,
                shim.shim_instance_id(),
                boot_seq.saturating_add(1),
            )
            .await;
            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
            return;
        }
    };
    let mut last_seen_frame_seq = boot_seq;
    let mut active_turn_is_historical_recovery = false;
    let mut historical_turn_steps: HashMap<String, u64> = cfg
        .persisted_reattach_state
        .persisted_turn_step_seqs
        .clone();
    let mut suspended_live_turn: Option<SuspendedAgyLiveTurn> = None;
    let effective_earliest_seq = crate::driver::effective_reattach_earliest_seq(
        shim.earliest_buffered_seq(),
        cfg.persisted_reattach_state
            .persisted_attribution_earliest_seq,
    );
    let mut reattach_router = if is_reattached {
        hydrate_persisted_deferred_prompts_with_settlement(
            &cfg.persisted_deferred_prompts,
            shim.dispatched_prompts(),
            &cfg.persisted_reattach_state.extra_dispatched_prompts,
            &cfg.persisted_settled_turn_ids,
            &cfg.persisted_reattach_state.settled_within_confirmed_cursor,
            active_turn_id.as_deref(),
            boot_seq,
            effective_earliest_seq,
            ack_latest_seq,
            cfg.persisted_reattach_state
                .persisted_status_settled_at_boot,
            cfg.persisted_reattach_state.max_settled_shim_seq,
            &cfg.persisted_reattach_state
                .active_pending_dispatch_turn_ids,
            &mut seen_prompt_ids,
            &mut pending_interrupt_replacement,
            &mut pending_human_steers,
            &mut pending_prompts,
        )
    } else {
        crate::driver::ReattachReplayRouter::default()
    };
    let mut boot_deferred_drain_pending =
        is_reattached && reattach_router.is_replaying(last_seen_frame_seq);
    emit_shim_frame_boundary(&evt_tx, boot_seq).await;
    let mut pending_frame_boundary: Option<u64> = None;

    // R15-01 / R16-01 / R17-01 / R20-01: Resume any already-dispatched follow-up turn ready at
    // `boot_seq` WITHOUT writing to stdin, or once replay finishes dispatch the highest-priority
    // persisted deferred prompt.
    if is_reattached
        && !reattached_turn_in_flight
        && active_turn_id.is_none()
        && pending_perms.is_empty()
        && pending_elicits.is_empty()
    {
        if let Some(already) = reattach_router.pop_ready_at_boot(boot_seq) {
            reattached_turn_in_flight = true;
            active_turn_id = Some(already.turn_id.clone());
            active_prompt_rpc_key = rpc_registry.prompt_rpc_for_turn(&already.turn_id);
            active_turn_message_ids = already.message_ids;
            seg_state = AgyStreamSegmentState {
                turn_tag: already.turn_id.clone(),
                step_seq: historical_turn_steps
                    .get(&already.turn_id)
                    .copied()
                    .unwrap_or(0),
                ..AgyStreamSegmentState::default()
            };
            last_ask_question_raw = None;
            wakeup_tools.begin_turn();
            emit_turn_running_dispatched(
                &evt_tx,
                &already.turn_id,
                already.message_id,
                &active_turn_message_ids,
            )
            .await;
        } else if !reattach_router.is_replaying(last_seen_frame_seq)
            && !uncertain_prompts.has_new_turn()
            && let Some(next_q) = pop_next_queued_prompt(
                &mut pending_interrupt_replacement,
                &mut pending_human_steers,
                &mut pending_prompts,
            )
            && dispatch_queued_agy_prompt(
                next_q,
                true,
                true,
                &shim,
                &session_id,
                cfg.attachments_dir.as_deref(),
                prompt_media_caps,
                &mut next_rpc_id,
                &mut rpc_registry,
                &mut active_turn_id,
                &mut active_prompt_rpc_key,
                &mut autonomous_turn_id,
                &mut autonomous_waiting_source,
                &mut transcript_monitor,
                &mut replay_filter,
                &mut seg_state,
                &mut last_ask_question_raw,
                &mut wakeup_tools,
                &busy_retry_counts,
                &mut inject_handoff_on_next_prompt,
                &mut pending_handoff_context,
                &mut pending_interrupted_reply_handoff,
                &mut active_turn_message_ids,
                &mut last_dispatched_prompt,
                &mut pending_interrupt_replacement,
                &mut pending_human_steers,
                &mut pending_prompts,
                Some(&mut uncertain_prompts),
                &evt_tx,
            )
            .await
            .is_err()
        {
            return;
        }
    }

    if let Some(ref tx) = ready_tx {
        let _ = tx.send(crate::driver::DriverReadiness::Ready);
    }

    let mut uncertain_wake_deadline = ActorDeadline::new(Duration::from_millis(250));
    let mut failed_settlement_deadline = ActorDeadline::new(Duration::from_millis(350));

    loop {
        if pending_frame_boundary.is_some_and(|seq| {
            deferred_shim_frames
                .iter()
                .filter_map(ShimFrame::seq)
                .min()
                .is_some_and(|min_seq| seq >= min_seq)
        }) {
            pending_frame_boundary = None;
        } else {
            flush_pending_frame_boundary_if_safe(
                &mut pending_frame_boundary,
                &pending_attribution_frames,
                &failed_control_settlements,
                &cfg.shim_seq_tracker,
                &evt_tx,
            )
            .await;
        }
        if !reattach_router.is_replaying(last_seen_frame_seq) {
            if reattach_control_reconcile.is_due() && ready_replay_frames.is_empty() {
                if is_offline_replay {
                    reattach_control_reconcile.completed = true;
                } else {
                    let outcome = crate::driver::reconcile_reattach_control_ops(
                        &shim,
                        &evt_tx,
                        &mut rpc_registry,
                        &mut failed_control_settlements,
                        pending_frame_boundary,
                        |tf, tv| {
                            apply_agy_settled_control_field(
                                tf,
                                tv,
                                &canonical_base_ids,
                                &mut mode,
                                &mut current_base_model,
                                &mut active_effort,
                                &mut cfg.fast_mode,
                            )
                        },
                    )
                    .await;
                    reattach_control_reconcile.record_outcome(outcome);
                }
            }
            if suspended_live_turn.is_some()
                && (active_turn_id.is_none() || active_turn_is_historical_recovery)
            {
                if active_turn_is_historical_recovery {
                    if let Some(prev_tid) = active_turn_id.as_ref() {
                        historical_turn_steps.insert(prev_tid.clone(), seg_state.step_seq);
                    }
                    finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                }
                if let Some(suspended) = suspended_live_turn.take() {
                    active_turn_is_historical_recovery = false;
                    reattached_turn_in_flight = suspended.reattached_turn_in_flight;
                    active_prompt_rpc_key = suspended.active_prompt_rpc_key;
                    active_turn_id = Some(suspended.turn_id.clone());
                    active_turn_message_ids = suspended.message_ids;
                    seg_state = suspended.seg_state;
                    emit_turn_activated(&evt_tx, &suspended.turn_id, None).await;
                }
            }
            if boot_deferred_drain_pending {
                boot_deferred_drain_pending = false;
                if active_turn_id.is_none()
                    && autonomous_turn_id.is_none()
                    && !reattached_turn_in_flight
                    && pending_perms.is_empty()
                    && pending_elicits.is_empty()
                    && !reattach_router.has_pending_turns()
                    && !uncertain_prompts.has_new_turn()
                    && let Some(next_q) = pop_next_queued_prompt(
                        &mut pending_interrupt_replacement,
                        &mut pending_human_steers,
                        &mut pending_prompts,
                    )
                    && dispatch_queued_agy_prompt(
                        next_q,
                        true,
                        true,
                        &shim,
                        &session_id,
                        cfg.attachments_dir.as_deref(),
                        prompt_media_caps,
                        &mut next_rpc_id,
                        &mut rpc_registry,
                        &mut active_turn_id,
                        &mut active_prompt_rpc_key,
                        &mut autonomous_turn_id,
                        &mut autonomous_waiting_source,
                        &mut transcript_monitor,
                        &mut replay_filter,
                        &mut seg_state,
                        &mut last_ask_question_raw,
                        &mut wakeup_tools,
                        &busy_retry_counts,
                        &mut inject_handoff_on_next_prompt,
                        &mut pending_handoff_context,
                        &mut pending_interrupted_reply_handoff,
                        &mut active_turn_message_ids,
                        &mut last_dispatched_prompt,
                        &mut pending_interrupt_replacement,
                        &mut pending_human_steers,
                        &mut pending_prompts,
                        Some(&mut uncertain_prompts),
                        &evt_tx,
                    )
                    .await
                    .is_err()
                {
                    break;
                }
            }
        }
        let wake_deadline = compute_agy_next_wake_deadline(
            &brain_watch,
            last_maintenance_poll,
            &transcript_monitor,
            &subagent_monitors,
            &bg_tracker,
            pending_self_heal.as_ref(),
            active_turn_id.as_deref(),
            autonomous_turn_id.as_deref(),
            foreground_bg_wait,
            last_acp_update_at,
        );
        let Some(reattach_ready_before_rx) = check_reattach_ready_before_rx(
            "Antigravity",
            &cfg.agent_id,
            &cfg.persisted_reattach_state.shim_generation_id,
            shim.shim_instance_id(),
            last_seen_frame_seq,
            &mut pending_attribution_frames,
            &mut ready_replay_frames,
            &mut reattach_merger,
            &evt_tx,
        )
        .await
        else {
            break;
        };
        let reattach_retry_at = reattach_control_reconcile.retry_deadline();
        let uncertain_wake_needed = active_turn_id.is_none()
            && active_prompt_rpc_key.is_none()
            && ready_replay_frames.is_empty()
            && uncertain_prompts.has_new_turn()
            && (has_any_queued_prompt(
                &pending_interrupt_replacement,
                &pending_human_steers,
                &pending_prompts,
            ) || !pending_attribution_frames.is_empty());
        let uncertain_wake_at = uncertain_wake_deadline.sync(uncertain_wake_needed);
        let settlement_retry_at =
            failed_settlement_deadline.sync(!failed_control_settlements.is_empty());
        tokio::select! {
            biased;
            _ = wait_deadline(reattach_retry_at), if reattach_retry_at.is_some() => {}
            _ = wait_deadline(uncertain_wake_at), if uncertain_wake_at.is_some() =>
            {
                uncertain_wake_deadline.clear();
                if !pending_attribution_frames.is_empty() {
                    match crate::driver::check_pending_attribution_buffer(
                        &mut uncertain_prompts,
                        &cfg.shim_socket,
                        &shim,
                    )
                    .await
                    {
                        crate::driver::PendingBufferCheck::StillUnknownDefer => continue,
                        crate::driver::PendingBufferCheck::FlushAndReplay {
                            promote_without_seq,
                        } => {
                            if let Some(u) = promote_without_seq {
                                let _ = promote_uncertain_agy_turn(
                                    u,
                                    seg_state.current_frame_seq,
                                    true,
                                    false,
                                    false,
                                    false,
                                    &rpc_registry,
                                    &mut seen_prompt_ids,
                                    &mut autonomous_turn_id,
                                    &mut autonomous_waiting_source,
                                    &mut transcript_monitor,
                                    &mut replay_filter,
                                    &mut cancelling_active_turn,
                                    &mut turn_was_cancelled,
                                    &mut cancel_deadline,
                                    &mut active_turn_id,
                                    &mut reattached_turn_in_flight,
                                    &mut active_prompt_rpc_key,
                                    &mut active_turn_message_ids,
                                    &mut current_turn_user_prompt,
                                    &mut last_dispatched_prompt,
                                    &mut seg_state,
                                    &mut last_ask_question_raw,
                                    &mut wakeup_tools,
                                    &evt_tx,
                                )
                                .await;
                            }
                            if !drain_pending_attribution_or_fail_closed(
                                "Antigravity",
                                &cfg.agent_id,
                                "wake",
                                &mut pending_attribution_frames,
                                &mut ready_replay_frames,
                                None,
                                None,
                                &evt_tx,
                            )
                            .await
                            {
                                break;
                            }
                            continue;
                        }
                    }
                }
                match crate::driver::resolve_uncertain_prompt_for_new_send(
                    &mut uncertain_prompts,
                    &cfg.shim_socket,
                    &shim,
                    last_seen_frame_seq,
                )
                .await
                {
                    crate::driver::UncertainPreSendResolution::PromoteDeliveredAndQueue(u) => {
                        let _ = promote_uncertain_agy_turn(
                            u,
                            seg_state.current_frame_seq,
                            true,
                            false,
                            false,
                            false,
                            &rpc_registry,
                            &mut seen_prompt_ids,
                            &mut autonomous_turn_id,
                            &mut autonomous_waiting_source,
                            &mut transcript_monitor,
                            &mut replay_filter,
                            &mut cancelling_active_turn,
                            &mut turn_was_cancelled,
                            &mut cancel_deadline,
                            &mut active_turn_id,
                            &mut reattached_turn_in_flight,
                            &mut active_prompt_rpc_key,
                            &mut active_turn_message_ids,
                            &mut current_turn_user_prompt,
                            &mut last_dispatched_prompt,
                            &mut seg_state,
                            &mut last_ask_question_raw,
                            &mut wakeup_tools,
                            &evt_tx,
                        )
                        .await;
                    }
                    crate::driver::UncertainPreSendResolution::Clear => {
                        if let Some(next_q) = pop_next_queued_prompt(
                            &mut pending_interrupt_replacement,
                            &mut pending_human_steers,
                            &mut pending_prompts,
                        ) {
                            let (drain_shim_key, emit_activated_msg) =
                                derive_queued_drain_shim_key(&next_q, &busy_retry_counts);
                            let mut attempted_rpc_id: Option<i64> = None;
                            active_turn_message_ids = next_q.message_ids.clone();
                            last_dispatched_prompt = Some(next_q.clone());
                            if let Err(err) = dispatch_agy_prompt_inner(
                                &shim,
                                &session_id,
                                cfg.attachments_dir.as_deref(),
                                prompt_media_caps,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut active_turn_id,
                                &mut active_prompt_rpc_key,
                                &mut autonomous_turn_id,
                                &mut autonomous_waiting_source,
                                &mut transcript_monitor,
                                &mut replay_filter,
                                &mut seg_state,
                                &mut last_ask_question_raw,
                                &evt_tx,
                                next_q.turn_id.clone(),
                                next_q.prompt.clone(),
                                drain_shim_key.clone(),
                                emit_activated_msg,
                                None,
                                None,
                                Some(&mut attempted_rpc_id),
                            )
                            .await
                            {
                                let dropped = std::mem::take(&mut active_turn_message_ids);
                                last_dispatched_prompt = None;
                                if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                    record_uncertain_queued_dispatch(
                                        &mut uncertain_prompts,
                                        next_q.turn_id,
                                        drain_shim_key,
                                        next_q.prompt,
                                        dropped,
                                        attempted_rpc_id,
                                    );
                                } else {
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &next_q.turn_id,
                                        &dropped,
                                        AgentMessageDeliveryStatus::Dropped,
                                        None,
                                    )
                                    .await;
                                    if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                                        break;
                                    }
                                }
                            } else {
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &next_q.turn_id,
                                    &active_turn_message_ids,
                                    AgentMessageDeliveryStatus::Dispatched,
                                    None,
                                )
                                .await;
                            }
                        }
                    }
                    crate::driver::UncertainPreSendResolution::StillInFlightQueueBehind { .. } => {}
                }
            }
            maybe_cmd = cmd_rx.recv(), if !reattach_router.is_replaying(last_seen_frame_seq) && ready_replay_frames.is_empty() && deferred_shim_frames.is_empty() => {
                let Some(cmd) = maybe_cmd else { break; };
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
                        if delivery_receipt
                            .as_ref()
                            .is_some_and(|r| !r.try_begin_dispatch())
                        {
                            continue;
                        }
                        let is_dup = seen_prompt_ids.contains(message_id.as_deref());
                        if is_dup {
                            if let Some(ref receipt) = delivery_receipt {
                                receipt.acknowledge_without_activating(message_id.clone());
                            }
                            continue;
                        }
                        user_interrupted = false;
                        pending_self_heal = None;
                        consecutive_self_heals = 0;
                        let is_in_active_wakeup =
                            is_active_agy_wakeup(&autonomous_turn_id, &transcript_monitor);
                        let has_active_rpc_turn =
                            active_prompt_rpc_key.is_some() || active_turn_id.is_some();
                        if !has_active_rpc_turn
                            && uncertain_prompts.has_new_turn()
                            && !uncertain_prompts.contains_message_id(message_id.as_deref())
                        {
                            let mut queue_blocking_tid: Option<String> = None;
                            match crate::driver::resolve_uncertain_prompt_for_new_send(
                                &mut uncertain_prompts,
                                &cfg.shim_socket,
                                &shim,
                                last_seen_frame_seq,
                            )
                            .await
                            {
                                crate::driver::UncertainPreSendResolution::Clear => {}
                                crate::driver::UncertainPreSendResolution::PromoteDeliveredAndQueue(
                                    u,
                                ) => {
                                    let tid = promote_uncertain_agy_turn(
                                        u,
                                        seg_state.current_frame_seq,
                                        true,
                                        false,
                                        false,
                                        false,
                                        &rpc_registry,
                                        &mut seen_prompt_ids,
                                        &mut autonomous_turn_id,
                                        &mut autonomous_waiting_source,
                                        &mut transcript_monitor,
                                        &mut replay_filter,
                                        &mut cancelling_active_turn,
                                        &mut turn_was_cancelled,
                                        &mut cancel_deadline,
                                        &mut active_turn_id,
                                        &mut reattached_turn_in_flight,
                                        &mut active_prompt_rpc_key,
                                        &mut active_turn_message_ids,
                                        &mut current_turn_user_prompt,
                                        &mut last_dispatched_prompt,
                                        &mut seg_state,
                                        &mut last_ask_question_raw,
                                        &mut wakeup_tools,
                                        &evt_tx,
                                    )
                                    .await;
                                    queue_blocking_tid = Some(tid);
                                }
                                crate::driver::UncertainPreSendResolution::StillInFlightQueueBehind {
                                    blocking_turn_id,
                                } => {
                                    queue_blocking_tid = Some(blocking_turn_id);
                                }
                            }
                            if let Some(blocking_tid) = queue_blocking_tid {
                                seen_prompt_ids.record(message_id.as_deref());
                                let priority = if matches!(behavior, ActiveTurnBehavior::Interrupt)
                                {
                                    DeferredPromptPriority::InterruptReplacement
                                } else if origin == PromptOrigin::Human
                                    && matches!(behavior, ActiveTurnBehavior::Steer)
                                {
                                    DeferredPromptPriority::HumanSteer
                                } else {
                                    DeferredPromptPriority::Queue
                                };
                                if let Some(ref receipt) = delivery_receipt {
                                    receipt.acknowledge_deferred_in_queue(
                                        message_id.clone(),
                                        priority,
                                    );
                                }
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &turn_id,
                                    &message_ids,
                                    AgentMessageDeliveryStatus::Queued,
                                    Some(blocking_tid),
                                )
                                .await;
                                let queued = QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id,
                                };
                                match priority {
                                    DeferredPromptPriority::InterruptReplacement => {
                                        if let Some(prev_rep) =
                                            pending_interrupt_replacement.replace(queued)
                                        {
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                &prev_rep.turn_id,
                                                &prev_rep.message_ids,
                                                AgentMessageDeliveryStatus::Dropped,
                                                None,
                                            )
                                            .await;
                                        }
                                    }
                                    DeferredPromptPriority::HumanSteer => {
                                        pending_human_steers.push_back(queued);
                                    }
                                    DeferredPromptPriority::Queue => {
                                        pending_prompts.push_back(queued);
                                    }
                                }
                                continue;
                            }
                        }
                        let has_pending_gates =
                            !pending_perms.is_empty() || !pending_elicits.is_empty();
                        if has_active_rpc_turn || is_in_active_wakeup || has_pending_gates {
                            // Degrade agent-originated `Steer` to `Queue` so subagents/peers never
                            // inject mid-turn or disturb active human turns.
                            let effective_behavior = if origin == PromptOrigin::Agent
                                && matches!(behavior, ActiveTurnBehavior::Steer)
                            {
                                ActiveTurnBehavior::Queue
                            } else {
                                behavior
                            };
                            // When the foreground turn has already settled into passive
                            // `foreground_bg_wait` (`waiting:*`), treat queued notifications
                            // (`fin_*` / `tmr_*`) like an idle session and dispatch them
                            // immediately via non-destructive concurrent `session/prompt` (moving
                            // the old open RPC to `superseded_prompt_rpcs` with zero
                            // `session/cancel` so live background tasks stay alive).
                            let can_dispatch_during_fg_bg_wait = foreground_bg_wait
                                && has_active_rpc_turn
                                && !is_in_active_wakeup
                                && !has_pending_gates
                                && !cancelling_active_turn;
                            let blocking_tid = active_turn_id.clone().or_else(|| {
                                is_in_active_wakeup
                                    .then(|| autonomous_turn_id.clone())
                                    .flatten()
                            });
                            if matches!(effective_behavior, ActiveTurnBehavior::Queue)
                                && !can_dispatch_during_fg_bg_wait
                            {
                                // Always enqueue FIFO notifications/prompts even while awaiting
                                // permission or during an active autonomous wakeup (never drop
                                // unread wakeup output via `sync_silent_with_bg_tasks()`).
                                if let Some(ref receipt) = delivery_receipt {
                                    receipt.acknowledge_deferred_in_queue(
                                        message_id.clone(),
                                        DeferredPromptPriority::Queue,
                                    );
                                }
                                seen_prompt_ids.record(message_id.as_deref());
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &turn_id,
                                    &message_ids,
                                    AgentMessageDeliveryStatus::Queued,
                                    blocking_tid,
                                )
                                .await;
                                pending_prompts.push_back(QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id,
                                });
                                continue;
                            } else if matches!(effective_behavior, ActiveTurnBehavior::Interrupt) {
                                cancel_pending_agy_perms_and_elicits(
                                    &shim,
                                    &mut pending_perms,
                                    &mut pending_elicits,
                                    &mut pending_gate_order,
                                    &mut last_ask_question_raw,
                                )
                                .await;
                                flush_replay_buffers_to_stream(
                                    &mut replay_filter,
                                    &mut seg_state,
                                    &evt_tx,
                                )
                                .await;
                                replay_filter.clear_all();
                                wakeup_tools.clear_replay_generation();
                                if !foreground_bg_wait
                                    && let Some(partial) = snapshot_active_partial_reply(&seg_state)
                                {
                                    pending_cancelled_partial_reply = Some(partial);
                                }
                                foreground_bg_wait = false;
                                autonomous_turn_id = None;
                                autonomous_waiting_source = None;
                                last_foreground_wait_label = None;
                                last_acp_update_at = None;
                                transcript_monitor.reset_foreground_settle_state();
                                finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                                settle_cancelled_turn_resources(
                                    &mut bg_tracker,
                                    &mut wakeup_tools,
                                    &mut subagent_monitors,
                                    &evt_tx,
                                )
                                .await;
                                concurrently_dispatched_rpc_keys.clear();
                                busy_retry_counts.clear();
                                while let Some(sup) = superseded_prompt_rpcs.pop_front() {
                                    if let Some(ref tid) = sup.turn_id {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            tid,
                                            &sup.message_ids,
                                            AgentMessageDeliveryStatus::Settled,
                                            None,
                                        )
                                        .await;
                                    }
                                }
                                if has_active_rpc_turn {
                                    if let Some(ref receipt) = delivery_receipt {
                                        receipt.acknowledge_deferred_in_queue(
                                            message_id.clone(),
                                            DeferredPromptPriority::InterruptReplacement,
                                        );
                                    }
                                    seen_prompt_ids.record(message_id.as_deref());
                                    turn_was_cancelled = true;
                                    cancelling_active_turn = true;
                                    cancel_deadline = Some(
                                        tokio::time::Instant::now() + Duration::from_secs(10),
                                    );
                                    let cancel = json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/cancel",
                                        "params": { "sessionId": session_id }
                                    })
                                    .to_string();
                                    if shim.write_stdin_line(cancel).await.is_err() {
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            None,
                                            &mut pending_human_steers,
                                        )
                                        .await;
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            pending_interrupt_replacement.take(),
                                            &mut pending_prompts,
                                        )
                                        .await;
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &turn_id,
                                            &message_ids,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                        break;
                                    }
                                    if let Some(prev_rep) = pending_interrupt_replacement.take() {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &prev_rep.turn_id,
                                            &prev_rep.message_ids,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                    }
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &turn_id,
                                        &message_ids,
                                        AgentMessageDeliveryStatus::Queued,
                                        blocking_tid,
                                    )
                                    .await;
                                    pending_interrupt_replacement = Some(QueuedDriverPrompt {
                                        turn_id,
                                        prompt,
                                        message_ids,
                                        message_id,
                                    });
                                    continue;
                                }
                                // Active autonomous wakeup (`wakeup_*`) without an open Orbit
                                // `session/prompt` RPC (or orphaned pending gate): send
                                // `session/cancel` to stop the wakeup, clear wakeup state, and
                                // fall through to dispatch the replacement prompt directly.
                                if is_in_active_wakeup {
                                    let cancel = json!({
                                        "jsonrpc": "2.0",
                                        "method": "session/cancel",
                                        "params": { "sessionId": session_id }
                                    })
                                    .to_string();
                                    if shim.write_stdin_line(cancel).await.is_err() {
                                        if let Some(ref receipt) = delivery_receipt {
                                            receipt.acknowledge_without_activating(message_id.clone());
                                        }
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            None,
                                            &mut pending_human_steers,
                                        )
                                        .await;
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            pending_interrupt_replacement.take(),
                                            &mut pending_prompts,
                                        )
                                        .await;
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &turn_id,
                                            &message_ids,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                        break;
                                    }
                                }
                                autonomous_turn_id = None;
                                autonomous_wakeup_source = None;
                                transcript_monitor.sync_silent();
                                transcript_monitor.emit_pending_usage(&evt_tx).await;
                            } else if has_pending_gates {
                                // Option A: never drop or inject mid-gate while a permission or
                                // question approval is pending; queue non-destructively until the
                                // gate resolves and the active turn settles.
                                if let Some(ref receipt) = delivery_receipt {
                                    let priority = if origin == PromptOrigin::Human {
                                        DeferredPromptPriority::HumanSteer
                                    } else {
                                        DeferredPromptPriority::Queue
                                    };
                                    receipt.acknowledge_deferred_in_queue(
                                        message_id.clone(),
                                        priority,
                                    );
                                }
                                seen_prompt_ids.record(message_id.as_deref());
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &turn_id,
                                    &message_ids,
                                    AgentMessageDeliveryStatus::Queued,
                                    blocking_tid,
                                )
                                .await;
                                let queued = QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id,
                                };
                                if origin == PromptOrigin::Human {
                                    pending_human_steers.push_back(queued);
                                } else {
                                    pending_prompts.push_back(queued);
                                }
                                continue;
                            } else if cancelling_active_turn {
                                // An explicit Interrupt is already mid-flight; wait for `session/cancel`
                                // to settle before dispatching this prompt.
                                if let Some(ref receipt) = delivery_receipt {
                                    receipt.acknowledge_deferred_in_queue(
                                        message_id.clone(),
                                        DeferredPromptPriority::InterruptReplacement,
                                    );
                                }
                                seen_prompt_ids.record(message_id.as_deref());
                                if let Some(prev_rep) = pending_interrupt_replacement.take() {
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &prev_rep.turn_id,
                                        &prev_rep.message_ids,
                                        AgentMessageDeliveryStatus::Dropped,
                                        None,
                                    )
                                    .await;
                                }
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &turn_id,
                                    &message_ids,
                                    AgentMessageDeliveryStatus::Queued,
                                    blocking_tid,
                                )
                                .await;
                                pending_interrupt_replacement = Some(QueuedDriverPrompt {
                                    turn_id,
                                    prompt,
                                    message_ids,
                                    message_id,
                                });
                                continue;
                            } else if has_active_rpc_turn {
                                // `ActiveTurnBehavior::Steer` for human prompts: `agy acp` natively
                                // supports non-destructive mid-turn user message injection via a
                                // concurrent `session/prompt` WITHOUT `session/cancel`. Never send
                                // `session/cancel` or tear down `bg_tracker`/`subagent_monitors`,
                                // because `session/cancel` in `agy` force-kills ALL running
                                // subagents and background tasks/daemons!
                                let bg_deltas = transcript_monitor.poll_foreground_bg_deltas();
                                transcript_monitor
                                    .emit_live_context_telemetry(
                                        current_base_model.as_deref(),
                                        &evt_tx,
                                    )
                                    .await;
                                let prev_sub_len = subagent_monitors.len();
                                if !bg_deltas.is_empty() {
                                    apply_foreground_bg_deltas(
                                        &cfg.agent_id,
                                        bg_deltas,
                                        &mut wakeup_tools,
                                        &mut bg_tracker,
                                        &mut tool_cache,
                                        &mut subagent_monitors,
                                        &evt_tx,
                                    )
                                    .await;
                                }
                                if subagent_monitors.len() != prev_sub_len {
                                    brain_watch.set_targets(collect_agy_watch_targets(
                                        &transcript_monitor,
                                        &subagent_monitors,
                                    ));
                                }
                                flush_replay_buffers_to_stream(
                                    &mut replay_filter,
                                    &mut seg_state,
                                    &evt_tx,
                                )
                                .await;
                                replay_filter.clear_all();
                                wakeup_tools.clear_replay_generation();
                                foreground_bg_wait = false;
                                autonomous_turn_id = None;
                                autonomous_wakeup_source = None;
                                autonomous_waiting_source = None;
                                last_foreground_wait_label = None;
                                last_acp_update_at = None;
                                transcript_monitor.reset_foreground_settle_state();
                                finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                                let prev_tid = active_turn_id.take();
                                let prev_msg_ids = std::mem::take(&mut active_turn_message_ids);
                                let prev_dispatched = last_dispatched_prompt.take();
                                if let Some(prev_rpc_key) = active_prompt_rpc_key.take() {
                                    superseded_prompt_rpcs.push_back(SupersededAgyPrompt {
                                        rpc_key: prev_rpc_key,
                                        turn_id: prev_tid,
                                        message_ids: prev_msg_ids,
                                        dispatched_prompt: prev_dispatched,
                                    });
                                } else {
                                    reattached_turn_in_flight = false;
                                    if let Some(ref tid) = prev_tid {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            tid,
                                            &prev_msg_ids,
                                            AgentMessageDeliveryStatus::Settled,
                                            None,
                                        )
                                        .await;
                                    }
                                }
                                let with_handoff = if inject_handoff_on_next_prompt {
                                    inject_handoff_on_next_prompt = false;
                                    prepend_handoff_context(pending_handoff_context.take(), &prompt)
                                } else {
                                    prompt
                                };
                                let effective_prompt = prepend_interrupted_reply_handoff(
                                    pending_interrupted_reply_handoff.take(),
                                    &with_handoff,
                                );
                                let reused_rpc_id = message_id
                                    .as_deref()
                                    .and_then(|mid| uncertain_prompts.take_by_message_id(mid))
                                    .and_then(|u| u.rpc_u64)
                                    .and_then(|n| i64::try_from(n).ok());
                                let mut attempted_rpc_id: Option<i64> = None;
                                active_turn_message_ids = message_ids.clone();
                                last_dispatched_prompt = Some(QueuedDriverPrompt {
                                    turn_id: turn_id.clone(),
                                    prompt: effective_prompt.clone(),
                                    message_ids,
                                    message_id: message_id.clone(),
                                });
                                // Keep `wakeup_tools.current_turn_gen` intact so in-flight tools
                                // from the active turn continue binding to transcript bg task IDs.
                                if let Err(err) = dispatch_agy_prompt_inner(
                                    &shim,
                                    &session_id,
                                    cfg.attachments_dir.as_deref(),
                                    prompt_media_caps,
                                    &mut next_rpc_id,
                                    &mut rpc_registry,
                                    &mut active_turn_id,
                                    &mut active_prompt_rpc_key,
                                    &mut autonomous_turn_id,
                                    &mut autonomous_waiting_source,
                                    &mut transcript_monitor,
                                    &mut replay_filter,
                                    &mut seg_state,
                                    &mut last_ask_question_raw,
                                    &evt_tx,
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
                                    let dropped = std::mem::take(&mut active_turn_message_ids);
                                    last_dispatched_prompt = None;
                                    if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                        uncertain_prompts.record(
                                            crate::driver::UncertainPromptDispatch {
                                                turn_id: turn_id.clone(),
                                                message_id: message_id.clone(),
                                                prompt: effective_prompt,
                                                message_ids: dropped.clone(),
                                                rpc_key: attempted_rpc_id
                                                    .map(|id| RpcId::Num(id).as_key()),
                                                rpc_u64: attempted_rpc_id
                                                    .and_then(|id| u64::try_from(id).ok()),
                                                is_mid_turn_inject: false,
                                                codex_next_had_plan_collab: false,
                                            },
                                        );
                                    }
                                    if let Some(ref receipt) = delivery_receipt {
                                        crate::driver::reject_prompt_receipt_for_shim_err(
                                            receipt, &err,
                                        );
                                    }
                                    if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &turn_id,
                                            &dropped,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                        concurrently_dispatched_rpc_keys.clear();
                                busy_retry_counts.clear();
                                while let Some(sup) = superseded_prompt_rpcs.pop_front() {
                                            if let Some(ref tid) = sup.turn_id {
                                                emit_prompt_delivery(
                                                    &evt_tx,
                                                    tid,
                                                    &sup.message_ids,
                                                    AgentMessageDeliveryStatus::Dropped,
                                                    None,
                                                )
                                                .await;
                                            }
                                        }
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            None,
                                            &mut pending_human_steers,
                                        )
                                        .await;
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            pending_interrupt_replacement.take(),
                                            &mut pending_prompts,
                                        )
                                        .await;
                                        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                        break;
                                    }
                                    continue;
                                }
                                if let Some(ref new_rpc_key) = active_prompt_rpc_key {
                                    concurrently_dispatched_rpc_keys.insert(new_rpc_key.clone());
                                }
                                seen_prompt_ids.record(message_id.as_deref());
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &turn_id,
                                    &active_turn_message_ids,
                                    AgentMessageDeliveryStatus::Dispatched,
                                    None,
                                )
                                .await;
                                continue;
                            } else {
                                // `PromptOrigin::Human` + `ActiveTurnBehavior::Steer` during an
                                // active `wakeup_*` turn (no open RPC, no pending gates): flush
                                // and emit unread wakeup transcript steps first (never discard via
                                // `sync_silent_with_bg_tasks()`), preserve `bg_tracker` and
                                // `subagent_monitors`, and steer via concurrent `session/prompt`
                                // with zero `session/cancel`.
                                let prev_sub_len = subagent_monitors.len();
                                flush_agy_wakeup_steps_before_steer(
                                    &cfg.agent_id,
                                    &session_id,
                                    agy_data_dir.as_path(),
                                    &mut transcript_monitor,
                                    &mut wakeup_tools,
                                    &mut replay_filter,
                                    &mut bg_tracker,
                                    &mut tool_cache,
                                    &mut subagent_monitors,
                                    &mut consecutive_self_heals,
                                    &mut autonomous_turn_id,
                                    &mut autonomous_wakeup_source,
                                    &evt_tx,
                                )
                                .await;
                                if subagent_monitors.len() != prev_sub_len {
                                    brain_watch.set_targets(collect_agy_watch_targets(
                                        &transcript_monitor,
                                        &subagent_monitors,
                                    ));
                                }
                                foreground_bg_wait = false;
                                autonomous_waiting_source = None;
                                last_foreground_wait_label = None;
                                last_acp_update_at = None;
                                transcript_monitor.reset_foreground_settle_state();
                                finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                                let with_handoff = if inject_handoff_on_next_prompt {
                                    inject_handoff_on_next_prompt = false;
                                    prepend_handoff_context(pending_handoff_context.take(), &prompt)
                                } else {
                                    prompt
                                };
                                let effective_prompt = prepend_interrupted_reply_handoff(
                                    pending_interrupted_reply_handoff.take(),
                                    &with_handoff,
                                );
                                let reused_rpc_id = message_id
                                    .as_deref()
                                    .and_then(|mid| uncertain_prompts.take_by_message_id(mid))
                                    .and_then(|u| u.rpc_u64)
                                    .and_then(|n| i64::try_from(n).ok());
                                let mut attempted_rpc_id: Option<i64> = None;
                                active_turn_message_ids = message_ids.clone();
                                last_dispatched_prompt = Some(QueuedDriverPrompt {
                                    turn_id: turn_id.clone(),
                                    prompt: effective_prompt.clone(),
                                    message_ids,
                                    message_id: message_id.clone(),
                                });
                                if let Err(err) = dispatch_agy_prompt_inner(
                                    &shim,
                                    &session_id,
                                    cfg.attachments_dir.as_deref(),
                                    prompt_media_caps,
                                    &mut next_rpc_id,
                                    &mut rpc_registry,
                                    &mut active_turn_id,
                                    &mut active_prompt_rpc_key,
                                    &mut autonomous_turn_id,
                                    &mut autonomous_waiting_source,
                                    &mut transcript_monitor,
                                    &mut replay_filter,
                                    &mut seg_state,
                                    &mut last_ask_question_raw,
                                    &evt_tx,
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
                                    let dropped = std::mem::take(&mut active_turn_message_ids);
                                    last_dispatched_prompt = None;
                                    if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                        uncertain_prompts.record(
                                            crate::driver::UncertainPromptDispatch {
                                                turn_id: turn_id.clone(),
                                                message_id: message_id.clone(),
                                                prompt: effective_prompt,
                                                message_ids: dropped.clone(),
                                                rpc_key: attempted_rpc_id
                                                    .map(|id| RpcId::Num(id).as_key()),
                                                rpc_u64: attempted_rpc_id
                                                    .and_then(|id| u64::try_from(id).ok()),
                                                is_mid_turn_inject: false,
                                                codex_next_had_plan_collab: false,
                                            },
                                        );
                                    }
                                    if let Some(ref receipt) = delivery_receipt {
                                        crate::driver::reject_prompt_receipt_for_shim_err(
                                            receipt, &err,
                                        );
                                    }
                                    if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            &turn_id,
                                            &dropped,
                                            AgentMessageDeliveryStatus::Dropped,
                                            None,
                                        )
                                        .await;
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            None,
                                            &mut pending_human_steers,
                                        )
                                        .await;
                                        emit_dropped_queued_prompts(
                                            &evt_tx,
                                            pending_interrupt_replacement.take(),
                                            &mut pending_prompts,
                                        )
                                        .await;
                                        let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                        break;
                                    }
                                    continue;
                                }
                                if let Some(ref new_rpc_key) = active_prompt_rpc_key {
                                    concurrently_dispatched_rpc_keys.insert(new_rpc_key.clone());
                                }
                                seen_prompt_ids.record(message_id.as_deref());
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &turn_id,
                                    &active_turn_message_ids,
                                    AgentMessageDeliveryStatus::Dispatched,
                                    None,
                                )
                                .await;
                                continue;
                            }
                        }

                        foreground_bg_wait = false;
                        autonomous_waiting_source = None;
                        last_foreground_wait_label = None;
                        last_acp_update_at = None;
                        cancelling_active_turn = false;
                        turn_was_cancelled = false;
                        reset_session_on_cancel = false;
                        cancel_deadline = None;
                        let raw_prompt_for_history = prompt.clone();
                        if autonomous_turn_id.take().is_some() {
                            autonomous_wakeup_source = None;
                            let bg_deltas = transcript_monitor.sync_silent_with_bg_tasks();
                            transcript_monitor.emit_pending_usage(&evt_tx).await;
                            if !bg_deltas.is_empty() {
                                apply_foreground_bg_deltas(
                                    &cfg.agent_id,
                                    bg_deltas,
                                    &mut wakeup_tools,
                                    &mut bg_tracker,
                                    &mut tool_cache,
                                    &mut subagent_monitors,
                                    &evt_tx,
                                )
                                .await;
                            }
                        }
                        let with_handoff = if inject_handoff_on_next_prompt {
                            inject_handoff_on_next_prompt = false;
                            prepend_handoff_context(pending_handoff_context.take(), &prompt)
                        } else {
                            prompt
                        };
                        let effective_prompt = prepend_interrupted_reply_handoff(
                            pending_interrupted_reply_handoff.take(),
                            &with_handoff,
                        );
                        let reused_rpc_id = message_id
                            .as_deref()
                            .and_then(|mid| uncertain_prompts.take_by_message_id(mid))
                            .and_then(|u| u.rpc_u64)
                            .and_then(|n| i64::try_from(n).ok());
                        let mut attempted_rpc_id: Option<i64> = None;
                        current_turn_user_prompt = Some(raw_prompt_for_history);
                        active_turn_message_ids = message_ids.clone();
                        last_dispatched_prompt = Some(QueuedDriverPrompt {
                            turn_id: turn_id.clone(),
                            prompt: effective_prompt.clone(),
                            message_ids,
                            message_id: message_id.clone(),
                        });
                        wakeup_tools.begin_turn();
                        if let Err(err) = dispatch_agy_prompt_inner(
                            &shim,
                            &session_id,
                            cfg.attachments_dir.as_deref(),
                            prompt_media_caps,
                            &mut next_rpc_id,
                            &mut rpc_registry,
                            &mut active_turn_id,
                            &mut active_prompt_rpc_key,
                            &mut autonomous_turn_id,
                            &mut autonomous_waiting_source,
                            &mut transcript_monitor,
                            &mut replay_filter,
                            &mut seg_state,
                            &mut last_ask_question_raw,
                            &evt_tx,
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
                            let dropped = std::mem::take(&mut active_turn_message_ids);
                            last_dispatched_prompt = None;
                            if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                uncertain_prompts.record(crate::driver::UncertainPromptDispatch {
                                    turn_id: turn_id.clone(),
                                    message_id: message_id.clone(),
                                    prompt: effective_prompt,
                                    message_ids: dropped.clone(),
                                    rpc_key: attempted_rpc_id.map(|id| RpcId::Num(id).as_key()),
                                    rpc_u64: attempted_rpc_id
                                        .and_then(|id| u64::try_from(id).ok()),
                                    is_mid_turn_inject: false,
                                    codex_next_had_plan_collab: false,
                                });
                            }
                            if let Some(ref receipt) = delivery_receipt {
                                crate::driver::reject_prompt_receipt_for_shim_err(receipt, &err);
                            }
                            if matches!(err, orbit_shim::ShimError::ChannelClosed) {
                                emit_prompt_delivery(
                                    &evt_tx,
                                    &turn_id,
                                    &dropped,
                                    AgentMessageDeliveryStatus::Dropped,
                                    None,
                                )
                                .await;
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    None,
                                    &mut pending_human_steers,
                                )
                                .await;
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    pending_interrupt_replacement.take(),
                                    &mut pending_prompts,
                                )
                                .await;
                                break;
                            }
                            continue;
                        }
                        seen_prompt_ids.record(message_id.as_deref());
                        emit_prompt_delivery(
                            &evt_tx,
                            &turn_id,
                            &active_turn_message_ids,
                            AgentMessageDeliveryStatus::Dispatched,
                            None,
                        )
                        .await;
                    }
                    DriverCommand::Interrupt => {
                        user_interrupted = true;
                        uncertain_prompts.clear();
                        pending_self_heal = None;
                        emit_dropped_queued_prompts(&evt_tx, None, &mut pending_human_steers)
                            .await;
                        let dropped_rep = pending_interrupt_replacement.take();
                        emit_dropped_queued_prompts(&evt_tx, dropped_rep, &mut pending_prompts)
                            .await;
                        while let Some(sup) = superseded_prompt_rpcs.pop_front() {
                            if let Some(ref tid) = sup.turn_id {
                                emit_prompt_delivery(
                                    &evt_tx,
                                    tid,
                                    &sup.message_ids,
                                    AgentMessageDeliveryStatus::Settled,
                                    None,
                                )
                                .await;
                            }
                        }
                        flush_replay_buffers_to_stream(&mut replay_filter, &mut seg_state, &evt_tx)
                            .await;
                        replay_filter.clear_all();
                        wakeup_tools.clear_replay_generation();
                        reset_session_on_cancel = false;
                        if !foreground_bg_wait
                            && let Some(partial) = snapshot_active_partial_reply(&seg_state)
                        {
                            pending_cancelled_partial_reply = Some(partial);
                        }
                        foreground_bg_wait = false;
                        autonomous_waiting_source = None;
                        last_foreground_wait_label = None;
                        last_acp_update_at = None;
                        transcript_monitor.reset_foreground_settle_state();
                        finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                        let had_active_rpc =
                            active_prompt_rpc_key.is_some() || active_turn_id.is_some();
                        let had_active_wakeup =
                            is_active_agy_wakeup(&autonomous_turn_id, &transcript_monitor);
                        cancelling_active_turn = had_active_rpc;
                        if had_active_rpc {
                            turn_was_cancelled = true;
                            cancel_deadline =
                                Some(tokio::time::Instant::now() + Duration::from_secs(10));
                        }
                        settle_cancelled_turn_resources(
                            &mut bg_tracker,
                            &mut wakeup_tools,
                            &mut subagent_monitors,
                            &evt_tx,
                        )
                        .await;
                        if autonomous_turn_id.take().is_some() || had_active_wakeup {
                            autonomous_wakeup_source = None;
                            autonomous_waiting_source = None;
                            transcript_monitor.sync_silent();
                            if !had_active_rpc {
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                    .await;
                            }
                        }
                        cancel_pending_agy_perms_and_elicits(
                            &shim,
                            &mut pending_perms,
                            &mut pending_elicits,
                            &mut pending_gate_order,
                            &mut last_ask_question_raw,
                        )
                        .await;
                        let cancel = json!({
                            "jsonrpc": "2.0",
                            "method": "session/cancel",
                            "params": { "sessionId": session_id }
                        })
                        .to_string();
                        if shim.write_stdin_line(cancel).await.is_err() {
                            let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                            break;
                        }
                    }
                    DriverCommand::InterruptAndDrainQueue => {
                        user_interrupted = false;
                        pending_self_heal = None;
                        while let Some(sup) = superseded_prompt_rpcs.pop_front() {
                            if let Some(ref tid) = sup.turn_id {
                                emit_prompt_delivery(
                                    &evt_tx,
                                    tid,
                                    &sup.message_ids,
                                    AgentMessageDeliveryStatus::Settled,
                                    None,
                                )
                                .await;
                            }
                        }
                        flush_replay_buffers_to_stream(&mut replay_filter, &mut seg_state, &evt_tx)
                            .await;
                        replay_filter.clear_all();
                        wakeup_tools.clear_replay_generation();
                        reset_session_on_cancel = false;
                        if !foreground_bg_wait
                            && let Some(partial) = snapshot_active_partial_reply(&seg_state)
                        {
                            pending_cancelled_partial_reply = Some(partial);
                        }
                        let had_active_rpc =
                            active_prompt_rpc_key.is_some() || active_turn_id.is_some();
                        let had_active_wakeup =
                            is_active_agy_wakeup(&autonomous_turn_id, &transcript_monitor);
                        let had_autonomous_turn = autonomous_turn_id.take().is_some();
                        foreground_bg_wait = false;
                        autonomous_wakeup_source = None;
                        autonomous_waiting_source = None;
                        last_foreground_wait_label = None;
                        last_acp_update_at = None;
                        transcript_monitor.reset_foreground_settle_state();
                        finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                        cancel_pending_agy_perms_and_elicits(
                            &shim,
                            &mut pending_perms,
                            &mut pending_elicits,
                            &mut pending_gate_order,
                            &mut last_ask_question_raw,
                        )
                        .await;
                        settle_cancelled_turn_resources(
                            &mut bg_tracker,
                            &mut wakeup_tools,
                            &mut subagent_monitors,
                            &evt_tx,
                        )
                        .await;
                        if had_active_rpc {
                            turn_was_cancelled = true;
                            cancelling_active_turn = true;
                            cancel_deadline =
                                Some(tokio::time::Instant::now() + Duration::from_secs(10));
                            let cancel = json!({
                                "jsonrpc": "2.0",
                                "method": "session/cancel",
                                "params": { "sessionId": session_id }
                            })
                            .to_string();
                            if shim.write_stdin_line(cancel).await.is_err() {
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    None,
                                    &mut pending_human_steers,
                                )
                                .await;
                                emit_dropped_queued_prompts(
                                    &evt_tx,
                                    pending_interrupt_replacement.take(),
                                    &mut pending_prompts,
                                )
                                .await;
                                let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                break;
                            }
                        } else {
                            if had_active_wakeup {
                                let cancel = json!({
                                    "jsonrpc": "2.0",
                                    "method": "session/cancel",
                                    "params": { "sessionId": session_id }
                                })
                                .to_string();
                                if shim.write_stdin_line(cancel).await.is_err() {
                                    emit_dropped_queued_prompts(
                                        &evt_tx,
                                        None,
                                        &mut pending_human_steers,
                                    )
                                    .await;
                                    emit_dropped_queued_prompts(
                                        &evt_tx,
                                        pending_interrupt_replacement.take(),
                                        &mut pending_prompts,
                                    )
                                    .await;
                                    let _ = evt_tx.send(DriverEvent::Exited { code: None }).await;
                                    break;
                                }
                                transcript_monitor.sync_silent();
                            }
                            if !uncertain_prompts.has_new_turn()
                                && let Some(next) = pop_next_queued_prompt(
                                    &mut pending_interrupt_replacement,
                                    &mut pending_human_steers,
                                    &mut pending_prompts,
                                )
                                && dispatch_queued_agy_prompt(
                                    next,
                                    true,
                                    false,
                                    &shim,
                                    &session_id,
                                    cfg.attachments_dir.as_deref(),
                                    prompt_media_caps,
                                    &mut next_rpc_id,
                                    &mut rpc_registry,
                                    &mut active_turn_id,
                                    &mut active_prompt_rpc_key,
                                    &mut autonomous_turn_id,
                                    &mut autonomous_waiting_source,
                                    &mut transcript_monitor,
                                    &mut replay_filter,
                                    &mut seg_state,
                                    &mut last_ask_question_raw,
                                    &mut wakeup_tools,
                                    &busy_retry_counts,
                                    &mut inject_handoff_on_next_prompt,
                                    &mut pending_handoff_context,
                                    &mut pending_interrupted_reply_handoff,
                                    &mut active_turn_message_ids,
                                    &mut last_dispatched_prompt,
                                    &mut pending_interrupt_replacement,
                                    &mut pending_human_steers,
                                    &mut pending_prompts,
                                    Some(&mut uncertain_prompts),
                                    &evt_tx,
                                )
                                .await
                                .is_err()
                            {
                                break;
                            } else if had_autonomous_turn || had_active_wakeup {
                                transcript_monitor.sync_silent();
                                let _ = evt_tx
                                    .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                    .await;
                            }
                        }
                    }
                    DriverCommand::SetMode { mode: new_mode, ack } => {
                        if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            start_agy_runtime_settings(
                                &shim,
                                &evt_tx,
                                &session_id,
                                &available_model_ids,
                                &canonical_base_ids,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut mode,
                                &mut current_base_model,
                                &mut active_effort,
                                &mut cfg.fast_mode,
                                &mut pending_fast_mode_rpcs,
                                &mut pending_control_batches,
                                Some(new_mode),
                                None,
                                None,
                                None,
                                ack,
                            )
                            .await;
                        }
                    }
                    DriverCommand::SetConfig {
                        model,
                        effort,
                        fast_mode,
                        ack,
                    } => {
                        if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            start_agy_runtime_settings(
                                &shim,
                                &evt_tx,
                                &session_id,
                                &available_model_ids,
                                &canonical_base_ids,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut mode,
                                &mut current_base_model,
                                &mut active_effort,
                                &mut cfg.fast_mode,
                                &mut pending_fast_mode_rpcs,
                                &mut pending_control_batches,
                                None,
                                model,
                                effort,
                                fast_mode,
                                ack,
                            )
                            .await;
                        }
                    }
                    DriverCommand::UpdateSettings {
                        mode: new_mode,
                        model,
                        effort,
                        fast_mode,
                        ack,
                    } => {
                        if ack.as_ref().is_none_or(|tx| tx.try_begin_dispatch()) {
                            start_agy_runtime_settings(
                                &shim,
                                &evt_tx,
                                &session_id,
                                &available_model_ids,
                                &canonical_base_ids,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                &mut mode,
                                &mut current_base_model,
                                &mut active_effort,
                                &mut cfg.fast_mode,
                                &mut pending_fast_mode_rpcs,
                                &mut pending_control_batches,
                                new_mode,
                                model,
                                effort,
                                fast_mode,
                                ack,
                            )
                            .await;
                        }
                    }
                    DriverCommand::ResolvePermission {
                        request_id,
                        decision,
                        delivery_receipt,
                    } => {
                        if let Some(p) = pending_perms.remove(&request_id) {
                            let outcome = p.perm_options.outcome_for_decision(decision.as_str());
                            let resp = json!({
                                "jsonrpc": "2.0",
                                "id": p.rpc_id,
                                "result": {
                                    "outcome": outcome
                                }
                            })
                            .to_string();
                            let require_ack = delivery_receipt.is_some();
                            if let Err(err) = crate::driver::write_permission_response_to_shim(
                                &shim,
                                &request_id,
                                decision.as_str(),
                                resp,
                                require_ack,
                            )
                            .await
                            {
                                pending_perms.insert(request_id.clone(), p);
                                if let Some(receipt) = delivery_receipt {
                                    receipt.confirm_err(format!(
                                        "failed to write Antigravity permission response to child stdin: {err}"
                                    ));
                                }
                            } else {
                                let rpc_id_json = serde_json::to_string(&p.rpc_id)
                                    .unwrap_or_else(|_| "null".to_string());
                                resolved_perms.record(
                                    rpc_id_json,
                                    p.source_shim_seq,
                                    request_id.clone(),
                                );
                                if let Some(receipt) = delivery_receipt {
                                    receipt.confirm_ok();
                                }
                                emit_agy_post_gate_status(
                                    &pending_perms,
                                    &pending_elicits,
                                    &mut pending_gate_order,
                                    &active_turn_id,
                                    &autonomous_turn_id,
                                    autonomous_wakeup_source.as_deref(),
                                    &bg_tracker,
                                    &evt_tx,
                                )
                                .await;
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
                        let perm = pending_perms.remove(&request_id);
                        // Antigravity ACP permission responses do not carry inline edited plan
                        // bodies. When the user edited the plan on `ApproveAndBuild`, decline
                        // the stale unedited gate cleanly so the daemon starts one clean build
                        // turn carrying the approved edited plan text after mode switch succeeds.
                        let has_edits = edited_plan_markdown
                            .as_deref()
                            .is_some_and(|s| !s.trim().is_empty());
                        let compute_outcome = |p: &PendingPerm| -> Value {
                            match action {
                                orbit_protocol::PlanApprovalAction::ApproveAndBuild
                                    if !has_edits =>
                                {
                                    p.perm_options.outcome_for_decision("allow")
                                }
                                _ => p.perm_options.deny_outcome(),
                            }
                        };

                        if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild) {
                            // Always exit native `plan` mode on Antigravity (mapping `FullAccess`
                            // to `"default"` on the wire while applying `SessionMode::FullAccess`
                            // locally for auto-approval) and wait for ack before releasing the gate.
                            let mode_str = match target_mode {
                                SessionMode::AcceptEdits => "accept-edits",
                                SessionMode::Plan => "plan",
                                SessionMode::Auto | SessionMode::FullAccess => "default",
                                _ => "default",
                            };
                            let rpc_key = match send_runtime_agy_control_rpc(
                                &shim,
                                &mut next_rpc_id,
                                &mut rpc_registry,
                                "session/set_mode",
                                json!({
                                    "sessionId": session_id,
                                    "modeId": mode_str
                                }),
                            )
                            .await
                            {
                                Ok(key) => key,
                                Err(err) => {
                                    if let Some(p) = perm {
                                        pending_perms.insert(request_id, p);
                                    }
                                    let msg = format!(
                                        "Failed to send Antigravity plan-approval session/set_mode: {err}"
                                    );
                                    let _ = evt_tx
                                        .send(DriverEvent::Notice {
                                            level: "warning".into(),
                                            message: msg.clone(),
                                        })
                                        .await;
                                    if let Some(r) = delivery_receipt {
                                        r.confirm_err(msg);
                                    }
                                    continue;
                                }
                            };
                            let deferred_perm = perm.map(|p| {
                                let outcome = compute_outcome(&p);
                                (p, outcome)
                            });
                            pending_plan_mode_switches.insert(
                                rpc_key,
                                PendingAgyPlanModeSwitch {
                                    request_id,
                                    target_mode,
                                    previous_mode: mode.clone(),
                                    deferred_perm,
                                    delivery_receipt,
                                },
                            );
                            continue;
                        }

                        if let Some(p) = perm {
                            let outcome = compute_outcome(&p);
                            let resp = json!({
                                "jsonrpc": "2.0",
                                "id": p.rpc_id,
                                "result": {
                                    "outcome": outcome
                                }
                            })
                            .to_string();
                            if shim.write_stdin_line(resp).await.is_err() {
                                if let Some(r) = delivery_receipt {
                                    r.confirm_err(
                                        "Antigravity shim stdin closed while sending plan approval",
                                    );
                                }
                            } else if let Some(r) = delivery_receipt {
                                r.confirm_ok();
                            }
                            emit_agy_post_gate_status(
                                &pending_perms,
                                &pending_elicits,
                                &mut pending_gate_order,
                                &active_turn_id,
                                &autonomous_turn_id,
                                autonomous_wakeup_source.as_deref(),
                                &bg_tracker,
                                &evt_tx,
                            )
                            .await;
                        } else if let Some(r) = delivery_receipt {
                            r.confirm_ok();
                        }
                    }
                    DriverCommand::AnswerQuestion { request_id, answers } => {
                        let mut resolved = false;
                        if let Some(p) = pending_perms.remove(&request_id)
                            && p.is_question
                        {
                            resolved = true;
                            let mut answers_map = serde_json::Map::new();
                            let mut content_map = serde_json::Map::new();
                            for (idx, q) in p.raw_questions.iter().enumerate() {
                                let joined = answers
                                    .get(idx)
                                    .map(|v| v.join(", "))
                                    .unwrap_or_default();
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
                            let _ = shim.write_stdin_line(resp).await;
                        } else if let Some(el) = pending_elicits.remove(&request_id) {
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
                            let _ = shim.write_stdin_line(resp).await;
                        }
                        if resolved {
                            emit_agy_post_gate_status(
                                &pending_perms,
                                &pending_elicits,
                                &mut pending_gate_order,
                                &active_turn_id,
                                &autonomous_turn_id,
                                autonomous_wakeup_source.as_deref(),
                                &bg_tracker,
                                &evt_tx,
                            )
                            .await;
                        }
                    }
                    DriverCommand::ConfirmUncertainPrompt {
                        turn_id,
                        message_id,
                        dispatched_after_seq,
                        mut receipt,
                    } => {
                        let mut promoted = false;
                        match crate::driver::resolve_confirm_uncertain_prompt(
                            &mut uncertain_prompts,
                            &cfg.shim_socket,
                            &shim,
                            &turn_id,
                            &message_id,
                            dispatched_after_seq,
                            last_seen_frame_seq,
                        )
                        .await
                        {
                            crate::driver::ConfirmUncertainOutcome::PromoteNow(u) => {
                                promoted = true;
                                if u.is_mid_turn_inject {
                                    seen_prompt_ids.record(u.message_id.as_deref());
                                    active_turn_message_ids.extend(u.message_ids.iter().cloned());
                                    let target_tid = active_turn_id.clone().unwrap_or(u.turn_id);
                                    emit_prompt_delivery(
                                        &evt_tx,
                                        &target_tid,
                                        &u.message_ids,
                                        AgentMessageDeliveryStatus::Dispatched,
                                        None,
                                    )
                                    .await;
                                } else {
                                    let _ = promote_uncertain_agy_turn(
                                        u,
                                        seg_state.current_frame_seq,
                                        true,
                                        false,
                                        false,
                                        false,
                                        &rpc_registry,
                                        &mut seen_prompt_ids,
                                        &mut autonomous_turn_id,
                                        &mut autonomous_waiting_source,
                                        &mut transcript_monitor,
                                        &mut replay_filter,
                                        &mut cancelling_active_turn,
                                        &mut turn_was_cancelled,
                                        &mut cancel_deadline,
                                        &mut active_turn_id,
                                        &mut reattached_turn_in_flight,
                                        &mut active_prompt_rpc_key,
                                        &mut active_turn_message_ids,
                                        &mut current_turn_user_prompt,
                                        &mut last_dispatched_prompt,
                                        &mut seg_state,
                                        &mut last_ask_question_raw,
                                        &mut wakeup_tools,
                                        &evt_tx,
                                    )
                                    .await;
                                }
                                if !drain_pending_attribution_or_fail_closed(
                                    "Antigravity",
                                    &cfg.agent_id,
                                    "confirm",
                                    &mut pending_attribution_frames,
                                    &mut ready_replay_frames,
                                    None,
                                    Some(&mut receipt),
                                    &evt_tx,
                                )
                                .await
                                {
                                    break;
                                }
                            }
                            crate::driver::ConfirmUncertainOutcome::DeferUntilAfterSeq(_) => {
                                if !drain_pending_attribution_or_fail_closed(
                                    "Antigravity",
                                    &cfg.agent_id,
                                    "deferred",
                                    &mut pending_attribution_frames,
                                    &mut ready_replay_frames,
                                    None,
                                    Some(&mut receipt),
                                    &evt_tx,
                                )
                                .await
                                {
                                    break;
                                }
                            }
                            crate::driver::ConfirmUncertainOutcome::NotFound => {}
                        }
                        if let Some(r) = receipt {
                            r.resolve(promoted);
                        }
                    }
                    DriverCommand::QueryWriteStatus { keys, receipt } => {
                        let res = shim
                            .query_write_status_in_band(&keys, std::time::Duration::from_millis(500))
                            .await
                            .ok();
                        receipt.resolve(res);
                    }
                    DriverCommand::Shutdown => {
                        let _ = shim.kill().await;
                        break;
                    }
                }
            }

            maybe_frame = async {
                if !ready_replay_frames.is_empty()
                    || reattach_ready_before_rx
                    || !deferred_shim_frames.is_empty()
                {
                    None
                } else {
                    shim.rx.recv().await
                }
            } => {
                let next_raw_frame = if ready_replay_frames.is_empty() && !reattach_ready_before_rx
                {
                    deferred_shim_frames.pop_front().or(maybe_frame)
                } else {
                    maybe_frame
                };
                let maybe_frame = match resolve_next_shim_frame(
                    "Antigravity",
                    &cfg.agent_id,
                    &cfg.persisted_reattach_state.shim_generation_id,
                    shim.shim_instance_id(),
                    last_seen_frame_seq,
                    reattach_ready_before_rx,
                    next_raw_frame,
                    &mut pending_attribution_frames,
                    &mut ready_replay_frames,
                    &mut reattach_merger,
                    &evt_tx,
                )
                .await
                {
                    NextShimFrameAction::Frame(f) => Some(f),
                    NextShimFrameAction::Skip => continue,
                    NextShimFrameAction::Eof => None,
                    NextShimFrameAction::FatalFailClosed => break,
                };
                let Some(frame) = maybe_frame else {
                    if !pending_attribution_frames.is_empty() {
                        match crate::driver::check_pending_attribution_buffer(
                            &mut uncertain_prompts,
                            &cfg.shim_socket,
                            &shim,
                        )
                        .await
                        {
                            crate::driver::PendingBufferCheck::FlushAndReplay {
                                promote_without_seq,
                            } => {
                                if let Some(u) = promote_without_seq {
                                    let _ = promote_uncertain_agy_turn(
                                        u,
                                        None,
                                        true,
                                        true,
                                        true,
                                        false,
                                        &rpc_registry,
                                        &mut seen_prompt_ids,
                                        &mut autonomous_turn_id,
                                        &mut autonomous_waiting_source,
                                        &mut transcript_monitor,
                                        &mut replay_filter,
                                        &mut cancelling_active_turn,
                                        &mut turn_was_cancelled,
                                        &mut cancel_deadline,
                                        &mut active_turn_id,
                                        &mut reattached_turn_in_flight,
                                        &mut active_prompt_rpc_key,
                                        &mut active_turn_message_ids,
                                        &mut current_turn_user_prompt,
                                        &mut last_dispatched_prompt,
                                        &mut seg_state,
                                        &mut last_ask_question_raw,
                                        &mut wakeup_tools,
                                        &evt_tx,
                                    )
                                    .await;
                                }
                                if pending_attribution_frames
                                    .drain_into_replay(
                                        &mut ready_replay_frames,
                                        Some(ShimFrame::Exited { code: None }),
                                    )
                                    .is_ok()
                                {
                                    continue;
                                }
                                pending_attribution_frames.preserve_on_exit(&uncertain_prompts, None);
                            }
                            crate::driver::PendingBufferCheck::StillUnknownDefer => {
                                pending_attribution_frames.preserve_on_exit(&uncertain_prompts, None);
                            }
                        }
                    }
                    ready_replay_frames.clear();
                    while let Some(sup) = superseded_prompt_rpcs.pop_front() {
                        if let Some(ref tid) = sup.turn_id {
                            emit_prompt_delivery(
                                &evt_tx,
                                tid,
                                &sup.message_ids,
                                AgentMessageDeliveryStatus::Dropped,
                                None,
                            )
                            .await;
                        }
                    }
                    drop_all_pending_and_active_prompts(
                        &evt_tx,
                        active_turn_id.as_deref(),
                        &mut active_turn_message_ids,
                        &mut pending_human_steers,
                        &mut pending_interrupt_replacement,
                        &mut pending_prompts,
                    )
                    .await;
                    break;
                };
                if !pending_attribution_frames.is_empty() {
                    let check_outcome = if matches!(frame, ShimFrame::Exited { .. }) {
                        crate::driver::check_pending_attribution_buffer(
                            &mut uncertain_prompts,
                            &cfg.shim_socket,
                            &shim,
                        )
                        .await
                    } else {
                        crate::driver::check_pending_attribution_buffer_throttled(
                            &mut uncertain_prompts,
                            &mut pending_attribution_frames,
                            &cfg.shim_socket,
                            &shim,
                        )
                        .await
                    };
                    match check_outcome {
                        crate::driver::PendingBufferCheck::StillUnknownDefer => {
                            if let ShimFrame::Exited { code } = frame {
                                pending_attribution_frames.preserve_on_exit(&uncertain_prompts, code);
                            } else {
                                if !push_pending_attribution_or_fail_closed(
                                    "Antigravity",
                                    &cfg.agent_id,
                                    &mut pending_attribution_frames,
                                    &mut ready_replay_frames,
                                    frame,
                                    &evt_tx,
                                )
                                .await
                                {
                                    break;
                                }
                                continue;
                            }
                        }
                        crate::driver::PendingBufferCheck::FlushAndReplay {
                            promote_without_seq,
                        } => {
                            if let Some(u) = promote_without_seq {
                                let _ = promote_uncertain_agy_turn(
                                    u,
                                    frame.seq(),
                                    true,
                                    false,
                                    false,
                                    false,
                                    &rpc_registry,
                                    &mut seen_prompt_ids,
                                    &mut autonomous_turn_id,
                                    &mut autonomous_waiting_source,
                                    &mut transcript_monitor,
                                    &mut replay_filter,
                                    &mut cancelling_active_turn,
                                    &mut turn_was_cancelled,
                                    &mut cancel_deadline,
                                    &mut active_turn_id,
                                    &mut reattached_turn_in_flight,
                                    &mut active_prompt_rpc_key,
                                    &mut active_turn_message_ids,
                                    &mut current_turn_user_prompt,
                                    &mut last_dispatched_prompt,
                                    &mut seg_state,
                                    &mut last_ask_question_raw,
                                    &mut wakeup_tools,
                                    &evt_tx,
                                )
                                .await;
                            }
                            if !drain_pending_attribution_or_fail_closed(
                                "Antigravity",
                                &cfg.agent_id,
                                "frame",
                                &mut pending_attribution_frames,
                                &mut ready_replay_frames,
                                Some(frame),
                                None,
                                &evt_tx,
                            )
                            .await
                            {
                                break;
                            }
                            continue;
                        }
                    }
                }
                let frame_seq = frame.seq();
                if !matches!(frame, ShimFrame::StdoutLine { .. }) {
                    pending_frame_boundary = frame_seq;
                    seg_state.current_frame_seq = pending_frame_boundary;
                    if let Some(seq) = pending_frame_boundary {
                        last_seen_frame_seq = last_seen_frame_seq.max(seq);
                        crate::driver::emit_shim_frame_begin(&evt_tx, seq).await;
                    }
                }
                match frame {
                    ShimFrame::StdoutLine { line, .. } => {
                        let parsed_pre = serde_json::from_str::<Value>(&line).ok();
                        if active_turn_id.is_none()
                            && active_prompt_rpc_key.is_none()
                            && uncertain_prompts.has_new_turn()
                            && let Some(ref val_pre) = parsed_pre
                        {
                            let has_id_pre = val_pre.get("id").filter(|v| !v.is_null()).is_some();
                            let method_pre = val_pre.get("method").and_then(Value::as_str);
                            let needs_frame_attr = (!has_id_pre
                                && method_pre == Some("session/update")
                                && !cancelling_active_turn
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
                                || (has_id_pre
                                    && method_pre == Some("session/request_permission"))
                                || (has_id_pre
                                    && method_pre.is_none()
                                    && (val_pre.pointer("/result/stopReason").is_some()
                                        || val_pre.get("error").is_some())
                                    && serde_json::from_value::<RpcId>(val_pre["id"].clone())
                                        .ok()
                                        .is_none_or(|rid| {
                                            !uncertain_prompts.contains_rpc_key(&rid.as_key())
                                        }));
                            if needs_frame_attr {
                                match crate::driver::resolve_uncertain_prompt_for_frame(
                                    &mut uncertain_prompts,
                                    &cfg.shim_socket,
                                    &shim,
                                    frame_seq,
                                )
                                .await
                                {
                                    crate::driver::UncertainFrameResolution::DeferAttribution => {
                                        if !push_pending_attribution_or_fail_closed(
                                            "Antigravity",
                                            &cfg.agent_id,
                                            &mut pending_attribution_frames,
                                            &mut ready_replay_frames,
                                            ShimFrame::StdoutLine {
                                                line,
                                                seq: frame_seq,
                                            },
                                            &evt_tx,
                                        )
                                        .await
                                        {
                                            break;
                                        }
                                        continue;
                                    }
                                    crate::driver::UncertainFrameResolution::Promote(u) => {
                                        let _ = promote_uncertain_agy_turn(
                                            u,
                                            frame_seq,
                                            false,
                                            false,
                                            false,
                                            false,
                                            &rpc_registry,
                                            &mut seen_prompt_ids,
                                            &mut autonomous_turn_id,
                                            &mut autonomous_waiting_source,
                                            &mut transcript_monitor,
                                            &mut replay_filter,
                                            &mut cancelling_active_turn,
                                            &mut turn_was_cancelled,
                                            &mut cancel_deadline,
                                            &mut active_turn_id,
                                            &mut reattached_turn_in_flight,
                                            &mut active_prompt_rpc_key,
                                            &mut active_turn_message_ids,
                                            &mut current_turn_user_prompt,
                                            &mut last_dispatched_prompt,
                                            &mut seg_state,
                                            &mut last_ask_question_raw,
                                            &mut wakeup_tools,
                                            &evt_tx,
                                        )
                                        .await;
                                    }
                                    crate::driver::UncertainFrameResolution::AttributeToPriorTurn => {}
                                }
                            }
                        }
                        pending_frame_boundary = frame_seq;
                        seg_state.current_frame_seq = pending_frame_boundary;
                        if let Some(seq) = pending_frame_boundary {
                            last_seen_frame_seq = last_seen_frame_seq.max(seq);
                            crate::driver::emit_shim_frame_begin(&evt_tx, seq).await;
                        }
                        if let Some(switched) = reattach_router
                            .take_turn_for_frame(pending_frame_boundary, active_turn_id.as_deref())
                        {
                            let already = switched.prompt;
                            if switched.historical_recovery {
                                if !active_turn_is_historical_recovery
                                    && let Some(live_tid) = active_turn_id.take()
                                {
                                    suspended_live_turn = Some(SuspendedAgyLiveTurn {
                                        turn_id: live_tid,
                                        message_ids: std::mem::take(&mut active_turn_message_ids),
                                        reattached_turn_in_flight,
                                        active_prompt_rpc_key: active_prompt_rpc_key.take(),
                                        seg_state: std::mem::take(&mut seg_state),
                                    });
                                } else {
                                    if let Some(prev_tid) = active_turn_id.as_ref() {
                                        historical_turn_steps
                                            .insert(prev_tid.clone(), seg_state.step_seq);
                                    }
                                    finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                                }
                                reset_session_on_cancel = false;
                                reattached_turn_in_flight = true;
                                active_turn_is_historical_recovery = true;
                                active_turn_id = Some(already.turn_id.clone());
                                active_prompt_rpc_key =
                                    rpc_registry.prompt_rpc_for_turn(&already.turn_id);
                                active_turn_message_ids = already.message_ids;
                                seg_state = AgyStreamSegmentState {
                                    turn_tag: already.turn_id.clone(),
                                    step_seq: historical_turn_steps
                                        .get(&already.turn_id)
                                        .copied()
                                        .unwrap_or(0),
                                    current_frame_seq: pending_frame_boundary,
                                    ..AgyStreamSegmentState::default()
                                };
                                hydrate_agy_turn_open_segments(
                                    &mut seg_state,
                                    &already.turn_id,
                                    reattach_boot_seq,
                                    &mut historical_open_segments,
                                );
                                last_ask_question_raw = None;
                                wakeup_tools.begin_turn();
                                emit_turn_activated(&evt_tx, &already.turn_id, already.message_id)
                                    .await;
                            } else {
                                if active_turn_is_historical_recovery {
                                    if let Some(prev_tid) = active_turn_id.as_ref() {
                                        historical_turn_steps
                                            .insert(prev_tid.clone(), seg_state.step_seq);
                                    }
                                    finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                                } else if active_turn_id.as_deref()
                                    != Some(already.turn_id.as_str())
                                {
                                    finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                                }
                                reset_session_on_cancel = false;
                                active_turn_is_historical_recovery = false;
                                if suspended_live_turn
                                    .as_ref()
                                    .is_some_and(|s| s.turn_id == already.turn_id)
                                    && let Some(mut suspended) = suspended_live_turn.take()
                                {
                                    suspended.seg_state.current_frame_seq = pending_frame_boundary;
                                    reattached_turn_in_flight = suspended.reattached_turn_in_flight;
                                    active_prompt_rpc_key = suspended.active_prompt_rpc_key;
                                    active_turn_id = Some(suspended.turn_id);
                                    active_turn_message_ids = if !suspended.message_ids.is_empty() {
                                        suspended.message_ids
                                    } else {
                                        already.message_ids
                                    };
                                    seg_state = suspended.seg_state;
                                } else {
                                    reattached_turn_in_flight = true;
                                    active_turn_id = Some(already.turn_id.clone());
                                    active_prompt_rpc_key =
                                        rpc_registry.prompt_rpc_for_turn(&already.turn_id);
                                    active_turn_message_ids = already.message_ids;
                                    seg_state = AgyStreamSegmentState {
                                        turn_tag: already.turn_id.clone(),
                                        step_seq: historical_turn_steps
                                            .get(&already.turn_id)
                                            .copied()
                                            .unwrap_or(0),
                                        current_frame_seq: pending_frame_boundary,
                                        ..AgyStreamSegmentState::default()
                                    };
                                    hydrate_agy_turn_open_segments(
                                        &mut seg_state,
                                        &already.turn_id,
                                        reattach_boot_seq,
                                        &mut historical_open_segments,
                                    );
                                    last_ask_question_raw = None;
                                    wakeup_tools.begin_turn();
                                }
                                emit_turn_running_dispatched(
                                    &evt_tx,
                                    &already.turn_id,
                                    already.message_id,
                                    &active_turn_message_ids,
                                )
                                .await;
                            }
                        }
                        let Ok(val) = serde_json::from_str::<Value>(&line) else { continue; };
                        let has_id = val.get("id").filter(|v| !v.is_null()).is_some();
                        let method = val.get("method").and_then(|v| v.as_str());

                        if has_id && method.is_none() {
                            // Response to our request (e.g. `session/prompt` completion)
                            if let Ok(rid) = serde_json::from_value::<RpcId>(val["id"].clone()) {
                                let key = rid.as_key();
                                let has_prompt_stop_reason =
                                    val.pointer("/result/stopReason").is_some();
                                if !has_prompt_stop_reason
                                    && let Some(enabled) = pending_fast_mode_rpcs.remove(&key)
                                {
                                    rpc_registry.remove_control_rpc_local(&key);
                                    rpc_registry
                                        .mark_rpc_resolved(&key, pending_frame_boundary)
                                        .await;
                                    if val.get("error").filter(|v| !v.is_null()).is_some() {
                                        let state_label = if enabled { "on" } else { "off" };
                                        let _ = evt_tx
                                            .send(DriverEvent::Notice {
                                                level: "info".into(),
                                                message: format!(
                                                    "Fast mode ({state_label}) saved; takes effect on next Antigravity session restart."
                                                ),
                                            })
                                            .await;
                                    }
                                    continue;
                                }
                                if !has_prompt_stop_reason
                                    && let Some(pending_switch) =
                                        pending_plan_mode_switches.remove(&key)
                                {
                                    rpc_registry.remove_control_rpc_local(&key);
                                    rpc_registry
                                        .mark_rpc_resolved(&key, pending_frame_boundary)
                                        .await;
                                    if let Some(err_obj) =
                                        val.get("error").filter(|v| !v.is_null())
                                    {
                                        let err_msg = err_obj
                                            .get("message")
                                            .and_then(|v| v.as_str())
                                            .unwrap_or("session/set_mode failed");
                                        mode = pending_switch.previous_mode;
                                        if let Some((p, _)) = pending_switch.deferred_perm {
                                            pending_perms.insert(pending_switch.request_id, p);
                                        }
                                        let full_err = format!(
                                            "Failed to switch session mode before approving plan: {err_msg}"
                                        );
                                        let _ = evt_tx
                                            .send(DriverEvent::Notice {
                                                level: "error".into(),
                                                message: full_err.clone(),
                                            })
                                            .await;
                                        if let Some(r) = pending_switch.delivery_receipt {
                                            r.confirm_err(full_err);
                                        }
                                    } else {
                                        mode = pending_switch.target_mode;
                                        if let Some((p, outcome)) = pending_switch.deferred_perm {
                                            let resp = json!({
                                                "jsonrpc": "2.0",
                                                "id": p.rpc_id,
                                                "result": { "outcome": outcome }
                                            })
                                            .to_string();
                                            if shim.write_stdin_line(resp).await.is_err() {
                                                // Native `session/set_mode` already succeeded; drop
                                                // receipt as indeterminate so daemon never rolls
                                                // back to Plan or reopens the gate.
                                                drop(pending_switch.delivery_receipt);
                                                let _ = evt_tx
                                                    .send(DriverEvent::Notice {
                                                        level: "error".into(),
                                                        message: "Antigravity applied the target mode, but shim stdin closed before plan approval response could be written".into(),
                                                    })
                                                    .await;
                                            } else if let Some(r) = pending_switch.delivery_receipt {
                                                r.confirm_ok();
                                            }
                                            emit_agy_post_gate_status(
                                                &pending_perms,
                                                &pending_elicits,
                                                &mut pending_gate_order,
                                                &active_turn_id,
                                                &autonomous_turn_id,
                                                autonomous_wakeup_source.as_deref(),
                                                &bg_tracker,
                                                &evt_tx,
                                            )
                                            .await;
                                        } else if let Some(r) = pending_switch.delivery_receipt {
                                            r.confirm_ok();
                                        }
                                    }
                                    continue;
                                }
                                if !has_prompt_stop_reason
                                    && let Some(batch) = pending_control_batches.remove(&key)
                                {
                                    let response_error = val
                                        .get("error")
                                        .filter(|v| !v.is_null())
                                        .map(|err_val| {
                                            crate::driver::format_jsonrpc_control_error(
                                                &batch.current.method,
                                                err_val,
                                            )
                                        });
                                    let is_ok = response_error.is_none();
                                    let mut applied_newest = false;
                                    let res = crate::driver::settle_online_control_batch(
                                        "Antigravity",
                                        &shim,
                                        &evt_tx,
                                        &mut rpc_registry,
                                        &mut pending_control_batches,
                                        &mut failed_control_settlements,
                                        &mut pending_frame_boundary,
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
                                                    mode = md.clone();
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
                                                        current_base_model = next_base_model;
                                                        applied.model = Some(m);
                                                    }
                                                    if let Some(e) = requested_effort {
                                                        active_effort = next_effort;
                                                        applied.effort = Some(e);
                                                    }
                                                    None
                                                }
                                                AgySettingEffect::FastMode(enabled) => {
                                                    cfg.fast_mode = enabled;
                                                    applied.fast_mode = Some(enabled);
                                                    None
                                                }
                                            }
                                        },
                                    )
                                    .await;
                                    if let Some((Some(md), _)) = res.completed_local_only {
                                        mode = md;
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
                                            &mut canonical_base_ids,
                                            &mut current_base_model,
                                            &mut active_effort,
                                        );
                                    }
                                    continue;
                                }
                                if !has_prompt_stop_reason && rpc_registry.has_control_rpc(&key) {
                                    let response_error = val
                                        .get("error")
                                        .filter(|v| !v.is_null())
                                        .map(|err_val| {
                                            crate::driver::format_jsonrpc_control_error(
                                                "control_rpc",
                                                err_val,
                                            )
                                        });
                                    let is_ok = response_error.is_none();
                                    let can_resume_now = !is_offline_replay
                                        && !reattach_router.is_replaying(last_seen_frame_seq)
                                        && ready_replay_frames.is_empty();
                                    let mut applied_newest = false;
                                    let settled_ok = crate::driver::settle_detached_control_rpc(
                                        &shim,
                                        &evt_tx,
                                        &mut rpc_registry,
                                        &mut failed_control_settlements,
                                        &mut pending_frame_boundary,
                                        can_resume_now,
                                        &key,
                                        response_error,
                                        |tf, tv| {
                                            applied_newest = true;
                                            apply_agy_settled_control_field(
                                                tf,
                                                tv,
                                                &canonical_base_ids,
                                                &mut mode,
                                                &mut current_base_model,
                                                &mut active_effort,
                                                &mut cfg.fast_mode,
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
                                            &mut canonical_base_ids,
                                            &mut current_base_model,
                                            &mut active_effort,
                                        );
                                    }
                                    continue;
                                }
                                if let Some(pos) = superseded_prompt_rpcs
                                    .iter()
                                    .position(|sup| sup.rpc_key == key)
                                {
                                    concurrently_dispatched_rpc_keys.remove(&key);
                                    rpc_registry
                                        .mark_rpc_resolved(&key, pending_frame_boundary)
                                        .await;
                                    if let Some(sup) = superseded_prompt_rpcs.remove(pos)
                                        && let Some(ref tid) = sup.turn_id
                                        && !sup.message_ids.is_empty()
                                    {
                                        emit_prompt_delivery(
                                            &evt_tx,
                                            tid,
                                            &sup.message_ids,
                                            AgentMessageDeliveryStatus::Settled,
                                            None,
                                        )
                                        .await;
                                    }
                                    continue;
                                }
                                if active_prompt_rpc_key.is_none()
                                    && active_turn_id.is_none()
                                    && let Some(u) = uncertain_prompts.take_by_rpc_key(&key)
                                {
                                    let _ = promote_uncertain_agy_turn(
                                        u,
                                        pending_frame_boundary,
                                        true,
                                        false,
                                        false,
                                        true,
                                        &rpc_registry,
                                        &mut seen_prompt_ids,
                                        &mut autonomous_turn_id,
                                        &mut autonomous_waiting_source,
                                        &mut transcript_monitor,
                                        &mut replay_filter,
                                        &mut cancelling_active_turn,
                                        &mut turn_was_cancelled,
                                        &mut cancel_deadline,
                                        &mut active_turn_id,
                                        &mut reattached_turn_in_flight,
                                        &mut active_prompt_rpc_key,
                                        &mut active_turn_message_ids,
                                        &mut current_turn_user_prompt,
                                        &mut last_dispatched_prompt,
                                        &mut seg_state,
                                        &mut last_ask_question_raw,
                                        &mut wakeup_tools,
                                        &evt_tx,
                                    )
                                    .await;
                                }
                                // R34-01: Shared JSON-RPC response ownership check across live and
                                // cold-reattach paths.
                                let is_target_prompt_completion = (active_prompt_rpc_key.is_some()
                                    || reattached_turn_in_flight)
                                    && matches!(
                                        rpc_registry.classify_response(
                                            &val,
                                            &key,
                                            active_prompt_rpc_key.as_deref(),
                                        ),
                                        crate::driver::AcpRpcResponseMatch::TargetPromptCompletion
                                    );
                                if is_target_prompt_completion {
                                    let was_concurrent_dispatch =
                                        concurrently_dispatched_rpc_keys.remove(&key);
                                    rpc_registry
                                        .mark_rpc_resolved(&key, pending_frame_boundary)
                                        .await;
                                    let stop_reason = val
                                        .pointer("/result/stopReason")
                                        .and_then(|v| v.as_str());
                                    let was_cancelled = cancelling_active_turn
                                        || turn_was_cancelled
                                        || stop_reason == Some("cancelled");
                                    // If a stricter/older server rejects a concurrent prompt or
                                    // returns an explicit `session busy` JSON-RPC error, never
                                    // emit a false `Settled`: requeue/redeliver with a fresh shim
                                    // idempotency key (up to `MAX_CONCURRENT_BUSY_RETRIES`), or
                                    // surface a recoverable error while keeping the prompt pending.
                                    if !was_cancelled
                                        && let Some(err_obj) =
                                            val.get("error").filter(|v| !v.is_null())
                                    {
                                        let err_msg = err_obj
                                            .get("message")
                                            .and_then(|v| v.as_str())
                                            .unwrap_or("");
                                        let is_busy_err = is_agy_session_busy_error(err_msg);
                                        if !is_agy_missing_trajectory_error(err_msg)
                                            && (was_concurrent_dispatch
                                                || !superseded_prompt_rpcs.is_empty()
                                                || is_busy_err)
                                            && let Some(rejected) = last_dispatched_prompt.take()
                                        {
                                            let rejected_turn_id = rejected.turn_id.clone();
                                            let rejected_msg_ids =
                                                std::mem::take(&mut active_turn_message_ids);
                                            let retry_attempt = {
                                                let count = busy_retry_counts
                                                    .entry(rejected_turn_id.clone())
                                                    .or_insert(0);
                                                *count = count.saturating_add(1);
                                                *count
                                            };
                                            if let Some(prev) = superseded_prompt_rpcs.pop_back() {
                                                active_prompt_rpc_key = Some(prev.rpc_key);
                                                active_turn_id = prev.turn_id.clone();
                                                active_turn_message_ids = prev.message_ids;
                                                last_dispatched_prompt = prev.dispatched_prompt;
                                                if let Some(ref restored_tid) = active_turn_id {
                                                    seg_state.turn_tag = restored_tid.clone();
                                                    let _ = evt_tx
                                                        .send(DriverEvent::StatusChanged(
                                                            AgentStatus::Running {
                                                                turn_id: restored_tid.clone(),
                                                            },
                                                        ))
                                                        .await;
                                                }
                                                emit_prompt_delivery(
                                                    &evt_tx,
                                                    &rejected_turn_id,
                                                    &rejected_msg_ids,
                                                    AgentMessageDeliveryStatus::Queued,
                                                    active_turn_id.clone(),
                                                )
                                                .await;
                                                pending_human_steers.push_front(rejected);
                                                continue;
                                            }
                                            reattached_turn_in_flight = false;
                                            cancelling_active_turn = false;
                                            turn_was_cancelled = false;
                                            cancel_deadline = None;
                                            active_prompt_rpc_key = None;
                                            active_turn_id = None;
                                            foreground_bg_wait = false;
                                            autonomous_turn_id = None;
                                            autonomous_waiting_source = None;
                                            last_foreground_wait_label = None;
                                            last_acp_update_at = None;
                                            transcript_monitor.reset_foreground_settle_state();
                                            if retry_attempt > MAX_CONCURRENT_BUSY_RETRIES {
                                                // Bounded busy retries exhausted: keep the prompt
                                                // pending (`Queued`) and report a recoverable error
                                                // WITHOUT ever emitting a false `Settled`!
                                                busy_retry_counts.remove(&rejected_turn_id);
                                                emit_prompt_delivery(
                                                    &evt_tx,
                                                    &rejected_turn_id,
                                                    &rejected_msg_ids,
                                                    AgentMessageDeliveryStatus::Queued,
                                                    None,
                                                )
                                                .await;
                                                pending_human_steers.push_front(rejected);
                                                let msg = if err_msg.is_empty() {
                                                    "Antigravity session remained busy across retries".to_string()
                                                } else {
                                                    err_msg.to_string()
                                                };
                                                let _ = evt_tx
                                                    .send(DriverEvent::StatusChanged(
                                                        AgentStatus::Error {
                                                            message: msg,
                                                            recoverable: true,
                                                        },
                                                    ))
                                                    .await;
                                                continue;
                                            }
                                            // The superseded prior RPC already completed (`end_turn`)
                                            // while this concurrent prompt was in flight and rejected
                                            // as busy. Never emit `Settled` for the unexecuted prompt;
                                            // mark `Queued` and immediately re-dispatch it on the now
                                            // idle session using a unique retry shim idempotency key.
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                &rejected_turn_id,
                                                &rejected_msg_ids,
                                                AgentMessageDeliveryStatus::Queued,
                                                None,
                                            )
                                            .await;
                                            let retry_prompt = rejected.prompt.clone();
                                            let retry_turn_id = rejected.turn_id.clone();
                                            let base_key = rejected
                                                .message_id
                                                .as_deref()
                                                .or_else(|| {
                                                    rejected.message_ids.first().map(String::as_str)
                                                });
                                            let retry_shim_key =
                                                derive_busy_retry_shim_key(base_key, retry_attempt);
                                            let mut attempted_rpc_id: Option<i64> = None;
                                            active_turn_message_ids = rejected.message_ids.clone();
                                            last_dispatched_prompt = Some(rejected);
                                            wakeup_tools.begin_turn();
                                            if let Err(err) = dispatch_agy_prompt_inner(
                                                &shim,
                                                &session_id,
                                                cfg.attachments_dir.as_deref(),
                                                prompt_media_caps,
                                                &mut next_rpc_id,
                                                &mut rpc_registry,
                                                &mut active_turn_id,
                                                &mut active_prompt_rpc_key,
                                                &mut autonomous_turn_id,
                                                &mut autonomous_waiting_source,
                                                &mut transcript_monitor,
                                                &mut replay_filter,
                                                &mut seg_state,
                                                &mut last_ask_question_raw,
                                                &evt_tx,
                                                retry_turn_id.clone(),
                                                retry_prompt.clone(),
                                                retry_shim_key.clone(),
                                                None,
                                                None,
                                                None,
                                                Some(&mut attempted_rpc_id),
                                            )
                                            .await
                                            {
                                                let dropped =
                                                    std::mem::take(&mut active_turn_message_ids);
                                                last_dispatched_prompt = None;
                                                if matches!(
                                                    err,
                                                    orbit_shim::ShimError::WriteAckTimedOut(_)
                                                ) {
                                                    uncertain_prompts.record(
                                                        crate::driver::UncertainPromptDispatch {
                                                            turn_id: retry_turn_id,
                                                            message_id: retry_shim_key,
                                                            prompt: retry_prompt,
                                                            message_ids: dropped,
                                                            rpc_key: attempted_rpc_id
                                                                .map(|id| RpcId::Num(id).as_key()),
                                                            rpc_u64: attempted_rpc_id.and_then(
                                                                |id| u64::try_from(id).ok(),
                                                            ),
                                                            is_mid_turn_inject: false,
                                                            codex_next_had_plan_collab: false,
                                                        },
                                                    );
                                                    continue;
                                                }
                                                emit_prompt_delivery(
                                                    &evt_tx,
                                                    &retry_turn_id,
                                                    &dropped,
                                                    AgentMessageDeliveryStatus::Dropped,
                                                    None,
                                                )
                                                .await;
                                                if matches!(err, orbit_shim::ShimError::ChannelClosed)
                                                {
                                                    emit_dropped_queued_prompts(
                                                        &evt_tx,
                                                        None,
                                                        &mut pending_human_steers,
                                                    )
                                                    .await;
                                                    emit_dropped_queued_prompts(
                                                        &evt_tx,
                                                        pending_interrupt_replacement.take(),
                                                        &mut pending_prompts,
                                                    )
                                                    .await;
                                                    let _ = evt_tx
                                                        .send(DriverEvent::Exited { code: None })
                                                        .await;
                                                    break;
                                                }
                                                continue;
                                            }
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                &retry_turn_id,
                                                &active_turn_message_ids,
                                                AgentMessageDeliveryStatus::Dispatched,
                                                None,
                                            )
                                            .await;
                                            continue;
                                        }
                                    }
                                    let reconcile_in_place_only =
                                        was_cancelled || pending_interrupt_replacement.is_some();
                                    reattached_turn_in_flight = false;
                                    cancelling_active_turn = false;
                                    turn_was_cancelled = false;
                                    cancel_deadline = None;
                                    active_prompt_rpc_key = None;
                                    foreground_bg_wait = false;
                                    autonomous_turn_id = None;
                                    autonomous_waiting_source = None;
                                    last_foreground_wait_label = None;
                                    last_acp_update_at = None;
                                    transcript_monitor.reset_foreground_settle_state();
                                    if !active_turn_is_historical_recovery {
                                        pending_perms.clear();
                                        pending_plan_mode_switches.clear();
                                        pending_elicits.clear();
                                        pending_gate_order.clear();
                                    } else if let Some(ref tid) = active_turn_id {
                                        historical_turn_steps.insert(tid.clone(), seg_state.step_seq);
                                    }
                                    last_ask_question_raw = None;
                                    // Finalize any streaming message buffers
                                    flush_replay_buffers_to_stream(
                                        &mut replay_filter,
                                        &mut seg_state,
                                        &evt_tx,
                                    )
                                    .await;
                                    replay_filter.clear_all();
                                    wakeup_tools.clear_replay_generation();
                                    finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                                    let finished_turn_id = active_turn_id.take();

                                    // Transparently recover when `session/load` silently accepted an
                                    // evicted Antigravity session ID and `session/prompt` then fails
                                    // with `trajectory not found`: open a fresh `session/new`, update
                                    // `persistence_ref`, carry over recent conversation context, and
                                    // re-dispatch the user's prompt seamlessly.
                                    if let Some(err_obj) = val.get("error") {
                                        let err_msg = err_obj
                                            .get("message")
                                            .and_then(|v| v.as_str())
                                            .unwrap_or("");
                                        if !recovered_missing_trajectory
                                            && is_agy_missing_trajectory_error(err_msg)
                                            && let Some(failed_q) = last_dispatched_prompt.take()
                                        {
                                            recovered_missing_trajectory = true;
                                            let old_short: String =
                                                session_id.chars().take(8).collect();
                                            warn!(
                                                agent_id = %cfg.agent_id,
                                                old_session_id = %session_id,
                                                error = %err_msg,
                                                "Antigravity trajectory missing on disk; transparently recreating session with conversation handoff"
                                            );
                                            match open_agy_session(
                                                &cfg,
                                                &mut shim,
                                                &mut next_rpc_id,
                                                &mut rpc_registry,
                                                &mut pending_rpcs,
                                                AgySessionOpenMode::New,
                                                current_base_model.as_deref(),
                                                active_effort,
                                                &mode,
                                                Some(&mut deferred_shim_frames),
                                            )
                                            .await
                                            {
                                                Ok(fresh) => {
                                                    sync_post_open_agy_session_frame_seq(
                                                        &cfg,
                                                        &mut last_seen_frame_seq,
                                                        &mut pending_frame_boundary,
                                                        fresh.saw_unhandled_frame,
                                                        pending_attribution_frames.is_empty()
                                                            && deferred_shim_frames.is_empty(),
                                                        &evt_tx,
                                                    )
                                                    .await;
                                                    session_id = fresh.session_id;
                                                    available_model_ids = fresh.available_model_ids;
                                                    canonical_base_ids = fresh.canonical_base_ids;
                                                    current_base_model = fresh.current_base_model;
                                                    active_effort = fresh.effective_effort;
                                                    transcript_monitor =
                                                        AgyTranscriptMonitor::from_brain_dir_with_session(
                                                            agy_data_dir.join("brain").join(&session_id),
                                                            &session_id,
                                                        );
                                                    transcript_monitor.sync_silent();
                                                    transcript_monitor.discard_historical_usage();
                                                    replay_filter.clear_all();
                                                    wakeup_tools.clear_replay_generation();
                                                    brain_watch.set_targets(
                                                        collect_agy_watch_targets(
                                                            &transcript_monitor,
                                                            &subagent_monitors,
                                                        ),
                                                    );
                                                    let _ = evt_tx
                                                        .send(DriverEvent::SessionInitialized {
                                                            persistence_ref: session_id.clone(),
                                                            model: current_base_model.clone(),
                                                        })
                                                        .await;
                                                    let _ = evt_tx
                                                        .send(DriverEvent::Notice {
                                                            level: "info".into(),
                                                            message: format!(
                                                                "Previous Antigravity session ({old_short}…) was evicted from local cache; automatically started a fresh session with recent conversation context restored."
                                                            ),
                                                        })
                                                        .await;
                                                    let recovered_prompt = prepend_handoff_context(
                                                        pending_handoff_context.take(),
                                                        &failed_q.prompt,
                                                    );
                                                    last_dispatched_prompt =
                                                        Some(QueuedDriverPrompt {
                                                            turn_id: failed_q.turn_id.clone(),
                                                            prompt: recovered_prompt.clone(),
                                                            message_ids: failed_q.message_ids,
                                                            message_id: failed_q.message_id,
                                                        });
                                                    wakeup_tools.begin_turn();
                                                    if dispatch_agy_prompt(
                                                        &shim,
                                                        &session_id,
                                                        cfg.attachments_dir.as_deref(),
                                                        prompt_media_caps,
                                                        &mut next_rpc_id,
                                                        &mut rpc_registry,
                                                        &mut active_turn_id,
                                                        &mut active_prompt_rpc_key,
                                                        &mut autonomous_turn_id,
                                                        &mut autonomous_waiting_source,
                                                        &mut transcript_monitor,
                                                        &mut replay_filter,
                                                        &mut seg_state,
                                                        &mut last_ask_question_raw,
                                                        &evt_tx,
                                                        failed_q.turn_id.clone(),
                                                        recovered_prompt,
                                                        None,
                                                        None,
                                                    )
                                                    .await
                                                    .is_err()
                                                    {
                                                        let dropped = std::mem::take(
                                                            &mut active_turn_message_ids,
                                                        );
                                                        emit_prompt_delivery(
                                                            &evt_tx,
                                                            &failed_q.turn_id,
                                                            &dropped,
                                                            AgentMessageDeliveryStatus::Dropped,
                                                            None,
                                                        )
                                                        .await;
                                                        emit_dropped_queued_prompts(
                                                            &evt_tx,
                                                            None,
                                                            &mut pending_human_steers,
                                                        )
                                                        .await;
                                                        emit_dropped_queued_prompts(
                                                            &evt_tx,
                                                            pending_interrupt_replacement.take(),
                                                            &mut pending_prompts,
                                                        )
                                                        .await;
                                                        break;
                                                    }
                                                    continue;
                                                }
                                                Err(reopen_err) => {
                                                    warn!(
                                                        agent_id = %cfg.agent_id,
                                                        error = %reopen_err,
                                                        "Failed to create fresh Antigravity session after missing trajectory"
                                                    );
                                                }
                                            }
                                        }
                                    }
                                    last_dispatched_prompt = None;
                                    let settled_msg_ids =
                                        std::mem::take(&mut active_turn_message_ids);
                                    let is_unexecuted_busy_error = val
                                        .get("error")
                                        .and_then(|e| e.get("message"))
                                        .and_then(|m| m.as_str())
                                        .is_some_and(is_agy_session_busy_error);
                                    if let Some(ref tid) = finished_turn_id {
                                        busy_retry_counts.remove(tid);
                                        if !is_unexecuted_busy_error {
                                            emit_prompt_delivery(
                                                &evt_tx,
                                                tid,
                                                &settled_msg_ids,
                                                AgentMessageDeliveryStatus::Settled,
                                                None,
                                            )
                                            .await;
                                        }
                                    }

                                    // Fast-forward transcript reader past foreground steps while still
                                    // capturing any newly spawned/completed background task IDs.
                                    let (bg_deltas, committed_texts) =
                                        transcript_monitor.sync_silent_for_turn_end();
                                    transcript_monitor
                                        .emit_live_context_telemetry(
                                            current_base_model.as_deref(),
                                            &evt_tx,
                                        )
                                        .await;
                                    if !is_unexecuted_busy_error {
                                        transcript_monitor.emit_pending_usage(&evt_tx).await;
                                    }
                                    let finished_user_prompt = current_turn_user_prompt.take();
                                    let should_reset_session = std::mem::take(&mut reset_session_on_cancel);
                                    if !was_cancelled && val.get("error").is_none() {
                                        if let Some(u_txt) = finished_user_prompt {
                                            let a_txt = committed_texts
                                                .last()
                                                .cloned()
                                                .or_else(|| seg_state.latest_msg_text.clone())
                                                .unwrap_or_default();
                                            committed_turns.push((u_txt, a_txt));
                                            if committed_turns.len() > 8 {
                                                committed_turns.remove(0);
                                            }
                                        }
                                    } else if was_cancelled
                                        && should_reset_session
                                        && pending_cancelled_partial_reply.is_none()
                                        && committed_texts.is_empty()
                                    {
                                        // Early thinking cancel produced no assistant output: open a
                                        // clean ACP session seeded strictly with completed turns so
                                        // the cancelled prompt cannot contaminate the next turn.
                                        if let Ok(fresh) = open_agy_session(
                                            &cfg,
                                            &mut shim,
                                            &mut next_rpc_id,
                                            &mut rpc_registry,
                                            &mut pending_rpcs,
                                            AgySessionOpenMode::New,
                                            current_base_model.as_deref(),
                                            active_effort,
                                            &mode,
                                            Some(&mut deferred_shim_frames),
                                        )
                                        .await
                                        {
                                            sync_post_open_agy_session_frame_seq(
                                                &cfg,
                                                &mut last_seen_frame_seq,
                                                &mut pending_frame_boundary,
                                                fresh.saw_unhandled_frame,
                                                pending_attribution_frames.is_empty()
                                                    && deferred_shim_frames.is_empty(),
                                                &evt_tx,
                                            )
                                            .await;
                                            let prev_session_id = session_id.clone();
                                            session_id = fresh.session_id;
                                            available_model_ids = fresh.available_model_ids;
                                            canonical_base_ids = fresh.canonical_base_ids;
                                            current_base_model = fresh.current_base_model;
                                            active_effort = fresh.effective_effort;
                                            transcript_monitor =
                                                AgyTranscriptMonitor::from_brain_dir_with_session(
                                                    agy_data_dir.join("brain").join(&session_id),
                                                    &session_id,
                                                );
                                            transcript_monitor.sync_silent();
                                            transcript_monitor.discard_historical_usage();
                                            replay_filter.clear_all();
                                            wakeup_tools.clear_replay_generation();
                                            brain_watch.set_targets(collect_agy_watch_targets(
                                                &transcript_monitor,
                                                &subagent_monitors,
                                            ));
                                            let _ = evt_tx
                                                .send(DriverEvent::SessionInitialized {
                                                    persistence_ref: session_id.clone(),
                                                    model: current_base_model.clone(),
                                                })
                                                .await;
                                            if session_id != prev_session_id
                                                && let Some(clean_ctx) =
                                                    format_agy_clean_turns_handoff(&committed_turns)
                                            {
                                                pending_handoff_context = Some(clean_ctx);
                                                inject_handoff_on_next_prompt = true;
                                            }
                                        }
                                    }
                                    if was_cancelled
                                        && let Some(partial) = pending_cancelled_partial_reply.take()
                                        && transcript_monitor.active_path().is_some()
                                        && !planner_texts_committed_reply(
                                            &committed_texts,
                                            &partial,
                                        )
                                    {
                                        pending_interrupted_reply_handoff =
                                            Some(format_interrupted_reply_handoff(&partial));
                                        if pending_interrupt_replacement.is_none() {
                                            let _ = evt_tx
                                                .send(DriverEvent::Notice {
                                                    level: "info".into(),
                                                    message: "Interrupted before completion; partial reply context will be carried into your next turn.".into(),
                                                })
                                                .await;
                                        }
                                    } else {
                                        pending_cancelled_partial_reply = None;
                                    }
                                    apply_foreground_bg_deltas_with_mode(
                                        &cfg.agent_id,
                                        bg_deltas,
                                        reconcile_in_place_only,
                                        was_cancelled,
                                        false,
                                        &mut wakeup_tools,
                                        &mut bg_tracker,
                                        &mut tool_cache,
                                        &mut subagent_monitors,
                                        &evt_tx,
                                    )
                                    .await;
                                    if !was_cancelled {
                                        materialize_due_unbound_bg_tasks(
                                            &cfg.agent_id,
                                            true,
                                            reconcile_in_place_only,
                                            &mut wakeup_tools,
                                            &mut bg_tracker,
                                            &mut tool_cache,
                                            &mut subagent_monitors,
                                            &evt_tx,
                                        )
                                        .await;
                                    }
                                    if was_cancelled {
                                        settle_cancelled_turn_resources(
                                            &mut bg_tracker,
                                            &mut wakeup_tools,
                                            &mut subagent_monitors,
                                            &evt_tx,
                                        )
                                        .await;
                                    } else {
                                        // Settle any non-background foreground tools left open when the turn ended
                                        let active_bg_calls = bg_tracker.active_call_ids();
                                        let settle_status = if val.get("error").is_some() {
                                            ToolCallStatus::Failed
                                        } else {
                                            ToolCallStatus::Completed
                                        };
                                        if reconcile_in_place_only {
                                            let settlements: Vec<(String, ToolCallStatus)> =
                                                wakeup_tools
                                                    .settle_open_tools(&active_bg_calls)
                                                    .into_iter()
                                                    .map(|(cid, _, _)| {
                                                        tool_cache.complete(&cid);
                                                        (cid, settle_status)
                                                    })
                                                    .collect();
                                            if !settlements.is_empty() {
                                                let _ = evt_tx
                                                    .send(DriverEvent::ReconcileBackgroundTasks(
                                                        settlements,
                                                    ))
                                                    .await;
                                            }
                                        } else {
                                            for (cid, detail, bg_info) in
                                                wakeup_tools.settle_open_tools(&active_bg_calls)
                                            {
                                                tool_cache.complete(&cid);
                                                let _ = evt_tx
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
                                    // Drain interrupted-replacement, priority human steer, or accepted FIFO queued prompt
                                    let was_historical_recovery =
                                        std::mem::take(&mut active_turn_is_historical_recovery);
                                    let replay_still_pending = reattach_router.has_pending_turns()
                                        || (was_historical_recovery
                                            && pending_frame_boundary.is_some_and(|s| {
                                                s < reattach_router.reattach_latest_seq()
                                            }));
                                    if let Some(already) =
                                        reattach_router.pop_ready_on_turn_end(pending_frame_boundary)
                                    {
                                        reset_session_on_cancel = false;
                                        active_turn_is_historical_recovery = false;
                                        if suspended_live_turn
                                            .as_ref()
                                            .is_some_and(|s| s.turn_id == already.turn_id)
                                            && let Some(mut suspended) = suspended_live_turn.take()
                                        {
                                            suspended.seg_state.current_frame_seq =
                                                pending_frame_boundary;
                                            reattached_turn_in_flight =
                                                suspended.reattached_turn_in_flight;
                                            active_prompt_rpc_key =
                                                suspended.active_prompt_rpc_key;
                                            active_turn_id = Some(suspended.turn_id);
                                            active_turn_message_ids =
                                                if !suspended.message_ids.is_empty() {
                                                    suspended.message_ids
                                                } else {
                                                    already.message_ids
                                                };
                                            seg_state = suspended.seg_state;
                                        } else {
                                            reattached_turn_in_flight = true;
                                            active_turn_id = Some(already.turn_id.clone());
                                            active_prompt_rpc_key =
                                                rpc_registry.prompt_rpc_for_turn(&already.turn_id);
                                            active_turn_message_ids = already.message_ids;
                                            seg_state = AgyStreamSegmentState {
                                                turn_tag: already.turn_id.clone(),
                                                step_seq: historical_turn_steps
                                                    .get(&already.turn_id)
                                                    .copied()
                                                    .unwrap_or(0),
                                                current_frame_seq: pending_frame_boundary,
                                                ..AgyStreamSegmentState::default()
                                            };
                                            hydrate_agy_turn_open_segments(
                                                &mut seg_state,
                                                &already.turn_id,
                                                reattach_boot_seq,
                                                &mut historical_open_segments,
                                            );
                                            last_ask_question_raw = None;
                                            wakeup_tools.begin_turn();
                                        }
                                        emit_turn_running_dispatched(
                                            &evt_tx,
                                            &already.turn_id,
                                            already.message_id,
                                            &active_turn_message_ids,
                                        )
                                        .await;
                                    } else if was_historical_recovery
                                        && !reattach_router.has_pending_turns()
                                        && let Some(mut suspended) = suspended_live_turn.take()
                                    {
                                        reset_session_on_cancel = false;
                                        suspended.seg_state.current_frame_seq =
                                            pending_frame_boundary;
                                        reattached_turn_in_flight =
                                            suspended.reattached_turn_in_flight;
                                        active_prompt_rpc_key = suspended.active_prompt_rpc_key;
                                        active_turn_id = Some(suspended.turn_id.clone());
                                        active_turn_message_ids = suspended.message_ids;
                                        seg_state = suspended.seg_state;
                                        emit_turn_activated(&evt_tx, &suspended.turn_id, None)
                                            .await;
                                    } else if !replay_still_pending
                                        && !uncertain_prompts.has_new_turn()
                                        && let Some(next_q) = pop_next_queued_prompt(
                                            &mut pending_interrupt_replacement,
                                            &mut pending_human_steers,
                                            &mut pending_prompts,
                                        )
                                    {
                                        reset_session_on_cancel = false;
                                        current_turn_user_prompt = Some(next_q.prompt.clone());
                                        if dispatch_queued_agy_prompt(
                                            next_q,
                                            true,
                                            false,
                                            &shim,
                                            &session_id,
                                            cfg.attachments_dir.as_deref(),
                                            prompt_media_caps,
                                            &mut next_rpc_id,
                                            &mut rpc_registry,
                                            &mut active_turn_id,
                                            &mut active_prompt_rpc_key,
                                            &mut autonomous_turn_id,
                                            &mut autonomous_waiting_source,
                                            &mut transcript_monitor,
                                            &mut replay_filter,
                                            &mut seg_state,
                                            &mut last_ask_question_raw,
                                            &mut wakeup_tools,
                                            &busy_retry_counts,
                                            &mut inject_handoff_on_next_prompt,
                                            &mut pending_handoff_context,
                                            &mut pending_interrupted_reply_handoff,
                                            &mut active_turn_message_ids,
                                            &mut last_dispatched_prompt,
                                            &mut pending_interrupt_replacement,
                                            &mut pending_human_steers,
                                            &mut pending_prompts,
                                            Some(&mut uncertain_prompts),
                                            &evt_tx,
                                        )
                                        .await
                                        .is_err()
                                        {
                                            break;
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
                                            agent_id = %cfg.agent_id,
                                            session_id = %session_id,
                                            error = %msg,
                                            "Antigravity ACP session/prompt failed"
                                        );
                                        let _ = evt_tx
                                            .send(DriverEvent::StatusChanged(AgentStatus::Error {
                                                message: msg,
                                                recoverable: true,
                                            }))
                                            .await;
                                    } else if !user_interrupted
                                        && !was_cancelled
                                        && bg_tracker.has_blocking_tasks()
                                    {
                                        // First-class background task state: remain active until all
                                        // tracked background tasks finish and their follow-up settles.
                                        let wait_tid =
                                            format!("bgwait_{}", uuid::Uuid::new_v4().simple());
                                        let label = bg_tracker.waiting_source_label();
                                        autonomous_turn_id = Some(wait_tid.clone());
                                        autonomous_waiting_source = Some(label.clone());
                                        let _ = evt_tx
                                            .send(DriverEvent::StatusChanged(
                                                AgentStatus::AutonomousWakeup {
                                                    turn_id: wait_tid,
                                                    source: label,
                                                },
                                            ))
                                            .await;
                                    } else {
                                        autonomous_waiting_source = None;
                                        let _ = evt_tx
                                            .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                                            .await;
                                    }
                                }
                            }
                        } else if !has_id && method == Some("session/update") {
                            if let Some(update) = val.pointer("/params/update") {
                                let update_kind = update
                                    .get("sessionUpdate")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("");
                                if update_kind == "config_option_update"
                                    && let Some(opts) =
                                        update.get("configOptions").and_then(|v| v.as_array())
                                {
                                    sync_agy_config_options(
                                        opts,
                                        &mut canonical_base_ids,
                                        &mut current_base_model,
                                        &mut active_effort,
                                    );
                                }
                                // During transcript-driven post-turn wakeup, still process tool_call /
                                // tool_call_update so ACP native IDs unify with `wake_tool_*` and
                                // background-task signal cancellations are detected immediately.
                                let in_post_turn_wakeup = active_turn_id.is_none()
                                    && autonomous_turn_id.is_some();
                                if !cancelling_active_turn
                                    && !in_post_turn_wakeup
                                    && active_turn_id.is_some()
                                {
                                    if is_foreground_activity_acp_update(update_kind) {
                                        last_acp_update_at = Some(Instant::now());
                                        wake_from_foreground_bg_wait(
                                            &mut foreground_bg_wait,
                                            &mut autonomous_turn_id,
                                            &mut last_foreground_wait_label,
                                            &mut autonomous_waiting_source,
                                            &active_turn_id,
                                            &mut transcript_monitor,
                                            &evt_tx,
                                            true,
                                            true,
                                        )
                                        .await;
                                    } else if !foreground_bg_wait
                                        && update_kind == "tool_call_update"
                                    {
                                        last_acp_update_at = Some(Instant::now());
                                    }
                                }
                                let is_idle_session = active_turn_id.is_none()
                                    && autonomous_turn_id.is_none();
                                // Before streaming the first chunk of a foreground reply, flush any
                                // background-task metadata already written to `transcript_full.jsonl`
                                // (e.g. `schedule` timers whose ACP update omits task IDs) so those
                                // tool calls keep their chronological `seq` BEFORE the reply in SQLite
                                // instead of spawning a detached step group below it.
                                if !cancelling_active_turn
                                    && !in_post_turn_wakeup
                                    && !is_idle_session
                                    && update_kind == "agent_message_chunk"
                                    && seg_state.active_msg_id.is_none()
                                {
                                    let bg_deltas =
                                        transcript_monitor.poll_foreground_bg_deltas_async().await;
                                    transcript_monitor
                                        .emit_live_context_telemetry(
                                            current_base_model.as_deref(),
                                            &evt_tx,
                                        )
                                        .await;
                                    let prev_sub_len = subagent_monitors.len();
                                    if !bg_deltas.is_empty() {
                                        apply_foreground_bg_deltas(
                                            &cfg.agent_id,
                                            bg_deltas,
                                            &mut wakeup_tools,
                                            &mut bg_tracker,
                                            &mut tool_cache,
                                            &mut subagent_monitors,
                                            &evt_tx,
                                        )
                                        .await;
                                    }
                                    materialize_due_unbound_bg_tasks(
                                        &cfg.agent_id,
                                        true,
                                        false,
                                        &mut wakeup_tools,
                                        &mut bg_tracker,
                                        &mut tool_cache,
                                        &mut subagent_monitors,
                                        &evt_tx,
                                    )
                                    .await;
                                    if subagent_monitors.len() != prev_sub_len {
                                        brain_watch.set_targets(collect_agy_watch_targets(
                                            &transcript_monitor,
                                            &subagent_monitors,
                                        ));
                                    }
                                }
                                let allow_update = should_allow_acp_session_update(
                                    cancelling_active_turn,
                                    active_turn_id.is_some(),
                                    autonomous_turn_id.is_some(),
                                    update_kind,
                                );
                                let prev_sub_len = subagent_monitors.len();
                                if allow_update
                                    && let Some(sig_cancel) = handle_acp_session_update(
                                        &cfg.agent_id,
                                        &session_id,
                                        update,
                                        in_post_turn_wakeup,
                                        &mut wakeup_tools,
                                        &mut replay_filter,
                                        &mut bg_tracker,
                                        &mut seg_state,
                                        &mut tool_cache,
                                        &mut subagent_monitors,
                                        &mut last_ask_question_raw,
                                        &evt_tx,
                                    )
                                    .await
                                    && !user_interrupted
                                    && pending_self_heal.is_none()
                                {
                                    pending_self_heal = Some(PendingSelfHeal {
                                        task_id: sig_cancel.task_id,
                                        reason: sig_cancel.reason,
                                        log_path: sig_cancel.log_path,
                                        output_tail: sig_cancel.output_tail,
                                        detected_at: Instant::now(),
                                        transcript_step_at_detect: transcript_monitor
                                            .max_seen_step(),
                                    });
                                }
                                if subagent_monitors.len() != prev_sub_len {
                                    brain_watch.set_targets(collect_agy_watch_targets(
                                        &transcript_monitor,
                                        &subagent_monitors,
                                    ));
                                }
                            }
                        } else if has_id && method == Some("session/request_permission") {
                            last_acp_update_at = Some(Instant::now());
                            wake_from_foreground_bg_wait(
                                &mut foreground_bg_wait,
                                &mut autonomous_turn_id,
                                &mut last_foreground_wait_label,
                                &mut autonomous_waiting_source,
                                &active_turn_id,
                                &mut transcript_monitor,
                                &evt_tx,
                                false,
                                true,
                            )
                            .await;
                            let effective_tid = active_turn_id
                                .clone()
                                .or_else(|| autonomous_turn_id.clone());
                            handle_acp_permission_request(
                                &val,
                                &mode,
                                &cfg.cwd,
                                cfg.attachments_dir.as_deref(),
                                &effective_tid,
                                pending_frame_boundary,
                                &shim,
                                &mut pending_perms,
                                &mut pending_gate_order,
                                &resolved_perms,
                                &evt_tx,
                            )
                            .await;
                        } else if has_id && method == Some("elicitation/create") {
                            last_acp_update_at = Some(Instant::now());
                            wake_from_foreground_bg_wait(
                                &mut foreground_bg_wait,
                                &mut autonomous_turn_id,
                                &mut last_foreground_wait_label,
                                &mut autonomous_waiting_source,
                                &active_turn_id,
                                &mut transcript_monitor,
                                &evt_tx,
                                false,
                                true,
                            )
                            .await;
                            let effective_tid = active_turn_id
                                .clone()
                                .or_else(|| autonomous_turn_id.clone());
                            handle_acp_elicitation_request(
                                &val,
                                &effective_tid,
                                last_ask_question_raw.as_deref(),
                                &mut pending_elicits,
                                &mut pending_gate_order,
                                &evt_tx,
                            )
                            .await;
                        }
                    }
                    ShimFrame::StderrLine { line, .. } => {
                        let trimmed = line.trim();
                        if !trimmed.is_empty() {
                            if let Some((category, notice_msg)) = classify_agy_stderr_notice(trimmed)
                            {
                                warn!(
                                    agent_id = %cfg.agent_id,
                                    session_id = %session_id,
                                    stderr_category = category,
                                    stderr = %trimmed,
                                    "Antigravity runtime reported fatal stderr error"
                                );
                                let now = Instant::now();
                                let should_emit = last_stderr_notice
                                    .get(category)
                                    .is_none_or(|prev| {
                                        now.duration_since(*prev) >= Duration::from_secs(30)
                                    });
                                if should_emit {
                                    last_stderr_notice.insert(category, now);
                                    let _ = evt_tx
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
                                        agent_id = %cfg.agent_id,
                                        session_id = %session_id,
                                        stderr = %trimmed,
                                        "Antigravity stderr"
                                    );
                                } else {
                                    tracing::debug!(
                                        agent_id = %cfg.agent_id,
                                        session_id = %session_id,
                                        stderr = %trimmed,
                                        "Antigravity stderr"
                                    );
                                }
                            }
                        }
                    }
                    ShimFrame::Exited { code } => {
                        crate::driver::fail_control_ops_on_exit(
                            code,
                            &mut rpc_registry,
                            &mut pending_control_batches,
                            &failed_control_settlements,
                            pending_frame_boundary,
                        )
                        .await;
                        while let Some(sup) = superseded_prompt_rpcs.pop_front() {
                            if let Some(ref tid) = sup.turn_id {
                                emit_prompt_delivery(
                                    &evt_tx,
                                    tid,
                                    &sup.message_ids,
                                    AgentMessageDeliveryStatus::Dropped,
                                    None,
                                )
                                .await;
                            }
                        }
                        drop_all_pending_and_active_prompts(
                            &evt_tx,
                            active_turn_id.as_deref(),
                            &mut active_turn_message_ids,
                            &mut pending_human_steers,
                            &mut pending_interrupt_replacement,
                            &mut pending_prompts,
                        )
                        .await;
                        if code != Some(0) {
                            warn!(
                                agent_id = %cfg.agent_id,
                                session_id = %session_id,
                                exit_code = ?code,
                                "Antigravity shim process exited"
                            );
                        } else {
                            info!(
                                agent_id = %cfg.agent_id,
                                session_id = %session_id,
                                exit_code = ?code,
                                "Antigravity shim process exited cleanly"
                            );
                        }
                        let _ = evt_tx.send(DriverEvent::Exited { code }).await;
                        flush_pending_frame_boundary_if_safe(
                            &mut pending_frame_boundary,
                            &pending_attribution_frames,
                            &failed_control_settlements,
                            &cfg.shim_seq_tracker,
                            &evt_tx,
                        )
                        .await;
                        break;
                    }
                    _ => {}
                }
            }

            _ = brain_watch.recv() => {
                last_maintenance_poll = Instant::now();
                if run_agy_maintenance_pass(
                    &cfg.agent_id,
                    &session_id,
                    cfg.attachments_dir.as_deref(),
                    prompt_media_caps,
                    &agy_data_dir,
                    &shim,
                    &mut next_rpc_id,
                    &mut rpc_registry,
                    &mut active_turn_id,
                    &mut active_prompt_rpc_key,
                    &mut reattached_turn_in_flight,
                    &mut superseded_prompt_rpcs,
                    &mut concurrently_dispatched_rpc_keys,
                    &mut busy_retry_counts,
                    &mut autonomous_turn_id,
                    &mut autonomous_wakeup_source,
                    &mut autonomous_waiting_source,
                    &mut foreground_bg_wait,
                    &mut last_foreground_wait_label,
                    &mut last_acp_update_at,
                    &mut pending_perms,
                    &mut pending_plan_mode_switches,
                    &mut pending_elicits,
                    &mut pending_gate_order,
                    &mut pending_interrupt_replacement,
                    &mut pending_human_steers,
                    &mut pending_prompts,
                    Some(&mut uncertain_prompts),
                    &mut last_dispatched_prompt,
                    &mut inject_handoff_on_next_prompt,
                    &mut pending_handoff_context,
                    &mut pending_interrupted_reply_handoff,
                    &mut active_turn_message_ids,
                    &mut transcript_monitor,
                    &mut wakeup_tools,
                    &mut replay_filter,
                    &mut bg_tracker,
                    &mut tool_cache,
                    &mut subagent_monitors,
                    &mut brain_watch,
                    &mut seg_state,
                    &mut last_ask_question_raw,
                    &mut pending_self_heal,
                    &mut consecutive_self_heals,
                    cancelling_active_turn,
                    user_interrupted,
                    current_base_model.as_deref(),
                    &evt_tx,
                )
                .await
                .is_err()
                {
                    break;
                }
            }

            _ = wait_deadline(wake_deadline), if wake_deadline.is_some() => {
                last_maintenance_poll = Instant::now();
                if run_agy_maintenance_pass(
                    &cfg.agent_id,
                    &session_id,
                    cfg.attachments_dir.as_deref(),
                    prompt_media_caps,
                    &agy_data_dir,
                    &shim,
                    &mut next_rpc_id,
                    &mut rpc_registry,
                    &mut active_turn_id,
                    &mut active_prompt_rpc_key,
                    &mut reattached_turn_in_flight,
                    &mut superseded_prompt_rpcs,
                    &mut concurrently_dispatched_rpc_keys,
                    &mut busy_retry_counts,
                    &mut autonomous_turn_id,
                    &mut autonomous_wakeup_source,
                    &mut autonomous_waiting_source,
                    &mut foreground_bg_wait,
                    &mut last_foreground_wait_label,
                    &mut last_acp_update_at,
                    &mut pending_perms,
                    &mut pending_plan_mode_switches,
                    &mut pending_elicits,
                    &mut pending_gate_order,
                    &mut pending_interrupt_replacement,
                    &mut pending_human_steers,
                    &mut pending_prompts,
                    Some(&mut uncertain_prompts),
                    &mut last_dispatched_prompt,
                    &mut inject_handoff_on_next_prompt,
                    &mut pending_handoff_context,
                    &mut pending_interrupted_reply_handoff,
                    &mut active_turn_message_ids,
                    &mut transcript_monitor,
                    &mut wakeup_tools,
                    &mut replay_filter,
                    &mut bg_tracker,
                    &mut tool_cache,
                    &mut subagent_monitors,
                    &mut brain_watch,
                    &mut seg_state,
                    &mut last_ask_question_raw,
                    &mut pending_self_heal,
                    &mut consecutive_self_heals,
                    cancelling_active_turn,
                    user_interrupted,
                    current_base_model.as_deref(),
                    &evt_tx,
                )
                .await
                .is_err()
                {
                    break;
                }
            }

            _ = wait_deadline(cancel_deadline), if cancel_deadline.is_some() => {
                cancel_deadline = None;
                cancelling_active_turn = false;
                turn_was_cancelled = false;
                reattached_turn_in_flight = false;
                active_prompt_rpc_key = None;
                foreground_bg_wait = false;
                autonomous_turn_id = None;
                autonomous_waiting_source = None;
                last_foreground_wait_label = None;
                last_acp_update_at = None;
                transcript_monitor.reset_foreground_settle_state();
                let timed_out_tid = active_turn_id.take();
                let settled_msg_ids = std::mem::take(&mut active_turn_message_ids);
                if let Some(ref tid) = timed_out_tid {
                    emit_prompt_delivery(
                        &evt_tx,
                        tid,
                        &settled_msg_ids,
                        AgentMessageDeliveryStatus::Settled,
                        None,
                    )
                    .await;
                }
                pending_perms.clear();
                pending_plan_mode_switches.clear();
                pending_elicits.clear();
                pending_gate_order.clear();
                autonomous_wakeup_source = None;
                last_ask_question_raw = None;
                flush_replay_buffers_to_stream(&mut replay_filter, &mut seg_state, &evt_tx).await;
                replay_filter.clear_all();
                wakeup_tools.clear_replay_generation();
                finalize_agy_stream_segments(&mut seg_state, &evt_tx).await;
                let (bg_deltas, committed_texts) = transcript_monitor.sync_silent_for_turn_end();
                transcript_monitor
                    .emit_live_context_telemetry(current_base_model.as_deref(), &evt_tx)
                    .await;
                transcript_monitor.emit_pending_usage(&evt_tx).await;
                current_turn_user_prompt = None;
                let timed_out_partial = pending_cancelled_partial_reply.take();
                let should_reset_on_timeout = std::mem::take(&mut reset_session_on_cancel)
                    || timed_out_partial.is_none();
                if let Some(partial) = timed_out_partial
                    && transcript_monitor.active_path().is_some()
                    && !planner_texts_committed_reply(&committed_texts, &partial)
                {
                    pending_interrupted_reply_handoff =
                        Some(format_interrupted_reply_handoff(&partial));
                } else if should_reset_on_timeout {
                    // Cancel deadline expired while Turn 1 may still be running inside `agy acp`:
                    // open a fresh `session/new` so late `session/update` frames from the aborted
                    // trajectory never bleed into Turn 2.
                    if let Ok(fresh) = open_agy_session(
                        &cfg,
                        &mut shim,
                        &mut next_rpc_id,
                        &mut rpc_registry,
                        &mut pending_rpcs,
                        AgySessionOpenMode::New,
                        current_base_model.as_deref(),
                        active_effort,
                        &mode,
                        Some(&mut deferred_shim_frames),
                    )
                    .await
                    {
                        sync_post_open_agy_session_frame_seq(
                            &cfg,
                            &mut last_seen_frame_seq,
                            &mut pending_frame_boundary,
                            fresh.saw_unhandled_frame,
                            pending_attribution_frames.is_empty()
                                && deferred_shim_frames.is_empty(),
                            &evt_tx,
                        )
                        .await;
                        let prev_session_id = session_id.clone();
                        session_id = fresh.session_id;
                        available_model_ids = fresh.available_model_ids;
                        canonical_base_ids = fresh.canonical_base_ids;
                        current_base_model = fresh.current_base_model;
                        active_effort = fresh.effective_effort;
                        transcript_monitor = AgyTranscriptMonitor::from_brain_dir_with_session(
                            agy_data_dir.join("brain").join(&session_id),
                            &session_id,
                        );
                        transcript_monitor.sync_silent();
                        transcript_monitor.discard_historical_usage();
                        replay_filter.clear_all();
                        wakeup_tools.clear_replay_generation();
                        brain_watch.set_targets(collect_agy_watch_targets(
                            &transcript_monitor,
                            &subagent_monitors,
                        ));
                        let _ = evt_tx
                            .send(DriverEvent::SessionInitialized {
                                persistence_ref: session_id.clone(),
                                model: current_base_model.clone(),
                            })
                            .await;
                        if session_id != prev_session_id
                            && let Some(clean_ctx) =
                                format_agy_clean_turns_handoff(&committed_turns)
                        {
                            pending_handoff_context = Some(clean_ctx);
                            inject_handoff_on_next_prompt = true;
                        }
                    }
                }
                apply_foreground_bg_deltas_with_mode(
                    &cfg.agent_id,
                    bg_deltas,
                    true,
                    true,
                    false,
                    &mut wakeup_tools,
                    &mut bg_tracker,
                    &mut tool_cache,
                    &mut subagent_monitors,
                    &evt_tx,
                )
                .await;
                settle_cancelled_turn_resources(
                    &mut bg_tracker,
                    &mut wakeup_tools,
                    &mut subagent_monitors,
                    &evt_tx,
                )
                .await;
                let _ = evt_tx
                    .send(DriverEvent::Notice {
                        level: "warning".into(),
                        message: "Antigravity cancel timed out waiting for turn settlement; resetting active turn state.".into(),
                    })
                    .await;
                while let Some(sup) = superseded_prompt_rpcs.pop_front() {
                    if let Some(ref tid) = sup.turn_id {
                        emit_prompt_delivery(
                            &evt_tx,
                            tid,
                            &sup.message_ids,
                            AgentMessageDeliveryStatus::Settled,
                            None,
                        )
                        .await;
                    }
                }
                if !uncertain_prompts.has_new_turn()
                    && let Some(next_q) = pop_next_queued_prompt(
                        &mut pending_interrupt_replacement,
                        &mut pending_human_steers,
                        &mut pending_prompts,
                    )
                {
                    if dispatch_queued_agy_prompt(
                        next_q,
                        false,
                        false,
                        &shim,
                        &session_id,
                        cfg.attachments_dir.as_deref(),
                        prompt_media_caps,
                        &mut next_rpc_id,
                        &mut rpc_registry,
                        &mut active_turn_id,
                        &mut active_prompt_rpc_key,
                        &mut autonomous_turn_id,
                        &mut autonomous_waiting_source,
                        &mut transcript_monitor,
                        &mut replay_filter,
                        &mut seg_state,
                        &mut last_ask_question_raw,
                        &mut wakeup_tools,
                        &busy_retry_counts,
                        &mut inject_handoff_on_next_prompt,
                        &mut pending_handoff_context,
                        &mut pending_interrupted_reply_handoff,
                        &mut active_turn_message_ids,
                        &mut last_dispatched_prompt,
                        &mut pending_interrupt_replacement,
                        &mut pending_human_steers,
                        &mut pending_prompts,
                        Some(&mut uncertain_prompts),
                        &evt_tx,
                    )
                    .await
                    .is_err()
                    {
                        break;
                    }
                } else {
                    let _ = evt_tx
                        .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                        .await;
                }
            }

            _ = wait_deadline(settlement_retry_at), if settlement_retry_at.is_some() => {
                failed_settlement_deadline.clear();
                let can_resume_now = !is_offline_replay
                    && !reattach_router.is_replaying(last_seen_frame_seq)
                    && ready_replay_frames.is_empty();
                crate::driver::retry_failed_control_settlements(
                    &shim,
                    &evt_tx,
                    &mut rpc_registry,
                    &mut failed_control_settlements,
                    &cfg.shim_seq_tracker,
                    last_seen_frame_seq,
                    pending_attribution_frames.oldest_seq(),
                    can_resume_now,
                    |tf, tv| {
                        apply_agy_settled_control_field(
                            tf,
                            tv,
                            &canonical_base_ids,
                            &mut mode,
                            &mut current_base_model,
                            &mut active_effort,
                            &mut cfg.fast_mode,
                        )
                    },
                )
                .await;
            }
        }
    }
}
