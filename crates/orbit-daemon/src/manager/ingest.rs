//! DriverEvent ingestion, typed event handlers, and timeline sanitization.

#[allow(unused_imports)]
use super::*;

pub(super) fn strip_internal_thinking_tags(raw: &str) -> String {
    if !raw.contains('<') {
        return raw.trim().to_string();
    }
    let mut out = raw.to_string();
    for (open_tag, close_tag) in [("<thinking>", "</thinking>"), ("<thought>", "</thought>")] {
        loop {
            let lower = out.to_ascii_lowercase();
            let Some(start) = lower.find(open_tag) else {
                break;
            };
            if let Some(rel_end) = lower[start + open_tag.len()..].find(close_tag) {
                let end = start + open_tag.len() + rel_end + close_tag.len();
                out.replace_range(start..end, "");
            } else {
                out.truncate(start);
                break;
            }
        }
    }
    out.trim().to_string()
}

pub(super) fn sanitize_timeline_payload(payload: &mut TimelinePayload) {
    if let TimelinePayload::ToolCall {
        detail:
            ToolCallDetail::FileEdit {
                unified_diff: Some(diff),
                ..
            },
        ..
    } = payload
    {
        *diff =
            orbit_providers::compact_unified_diff(diff, orbit_providers::MAX_UNIFIED_DIFF_BYTES);
    }
}

#[derive(Debug, Default)]
struct StatusTransitionEffects {
    should_check_auto_archive: bool,
    should_drain_queued_prompt: bool,
    should_mark_finished: bool,
    completed_running_turn: bool,
    compact_after_idle: bool,
    preempted_running_turn: bool,
    preempted_turn_id: Option<String>,
    status_was_background_waiting: bool,
    status_was_active_before: bool,
}

impl AgentOrchestrator {
    #[cfg(test)]
    pub(super) async fn ingest_driver_event(
        self: &Arc<Self>,
        agent_id: &str,
        expected_gen: u64,
        evt: DriverEvent,
    ) {
        let _ = Box::pin(self.ingest_driver_event_inner(
            agent_id,
            expected_gen,
            evt,
            true,
            false,
            None,
            false,
            None,
            0,
            "",
        ))
        .await;
    }

    pub(super) async fn ingest_driver_event_checked_with_shim_source(
        self: &Arc<Self>,
        agent_id: &str,
        expected_gen: u64,
        evt: DriverEvent,
        source_shim_seq: u64,
        source_shim_gen: &str,
    ) -> anyhow::Result<()> {
        let _ = Box::pin(self.ingest_driver_event_inner_with_cursor(
            agent_id,
            expected_gen,
            evt,
            true,
            false,
            None,
            true,
            None,
            source_shim_seq,
            source_shim_gen,
            None,
            None,
        ))
        .await?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn ingest_driver_event_checked_with_shim_source_and_cursor(
        self: &Arc<Self>,
        agent_id: &str,
        expected_gen: u64,
        evt: DriverEvent,
        source_shim_seq: u64,
        source_shim_gen: &str,
        advance_shim_cursor: Option<u64>,
        journal_cleanup: Option<(PathBuf, String)>,
    ) -> anyhow::Result<(bool, Option<u64>)> {
        Box::pin(self.ingest_driver_event_inner_with_cursor(
            agent_id,
            expected_gen,
            evt,
            true,
            false,
            None,
            true,
            None,
            source_shim_seq,
            source_shim_gen,
            advance_shim_cursor,
            journal_cleanup,
        ))
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn ingest_driver_event_inner(
        self: &Arc<Self>,
        agent_id: &str,
        expected_gen: u64,
        evt: DriverEvent,
        allow_buffer: bool,
        already_gen_validated: bool,
        forced_turn_id: Option<String>,
        strict_persist: bool,
        spill_checkpoint: Option<SpillReplayCheckpointArg>,
        source_shim_seq: u64,
        source_shim_gen: &str,
    ) -> anyhow::Result<()> {
        let _ = Box::pin(self.ingest_driver_event_inner_with_cursor(
            agent_id,
            expected_gen,
            evt,
            allow_buffer,
            already_gen_validated,
            forced_turn_id,
            strict_persist,
            spill_checkpoint,
            source_shim_seq,
            source_shim_gen,
            None,
            None,
        ))
        .await?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    async fn ingest_driver_event_inner_with_cursor(
        self: &Arc<Self>,
        agent_id: &str,
        expected_gen: u64,
        evt: DriverEvent,
        allow_buffer: bool,
        already_gen_validated: bool,
        forced_turn_id: Option<String>,
        strict_persist: bool,
        spill_checkpoint: Option<SpillReplayCheckpointArg>,
        source_shim_seq: u64,
        source_shim_gen: &str,
        advance_shim_cursor: Option<u64>,
        journal_cleanup: Option<(PathBuf, String)>,
    ) -> anyhow::Result<(bool, Option<u64>)> {
        let cur_gen = self.current_generation(agent_id).await;
        if cur_gen != expected_gen
            && (!already_gen_validated
                || matches!(
                    evt,
                    DriverEvent::StatusChanged(_) | DriverEvent::Exited { .. }
                ))
        {
            self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint.as_ref())
                .await?;
            return Ok((false, None));
        }
        // R15-03: When replaying an older unfinalized turn A's spill log while a newer turn B is
        // currently live on the same agent, skip stale historical `StatusChanged` / `Exited` events
        // so settling A never clobbers B's live `Running { turn_id: B }` status.
        if !allow_buffer
            && matches!(
                evt,
                DriverEvent::StatusChanged(_) | DriverEvent::Exited { .. }
            )
            && let Some(ref replay_tid) = forced_turn_id
            && self
                .unfinalized_prompts
                .read()
                .await
                .current_live_turn_by_agent
                .get(agent_id)
                .is_some_and(|live_tid| live_tid != replay_tid)
        {
            self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint.as_ref())
                .await?;
            return Ok((false, None));
        }

        // Phase 1: Control-settlement, frame-boundary, route registration, conflict & TurnActivated events.
        let Some(evt) = self
            .handle_control_settlement_event(
                agent_id,
                expected_gen,
                evt,
                allow_buffer,
                forced_turn_id.as_deref(),
                strict_persist,
                spill_checkpoint.as_ref(),
                source_shim_seq,
                source_shim_gen,
            )
            .await?
        else {
            return Ok((false, None));
        };

        // Phase 2: Turn attribution, receipt promotion, and Phase B unfinalized-prompt buffering.
        let Some((evt, resolved_turn_id)) = self
            .buffer_or_resolve_live_turn(
                agent_id,
                expected_gen,
                evt,
                allow_buffer,
                forced_turn_id,
                source_shim_seq,
                source_shim_gen,
            )
            .await?
        else {
            return Ok((false, None));
        };

        // Phase 3: Non-timeline usage, subagent, session metadata & delivery-status events.
        let Some(evt) = self
            .handle_usage_and_meta_event(
                agent_id,
                evt,
                resolved_turn_id.as_deref(),
                strict_persist,
                spill_checkpoint.as_ref(),
            )
            .await?
        else {
            return Ok((false, None));
        };

        // Phase 4: Timeline-producing events dispatched to crisp typed per-event handlers.
        let mut effects = StatusTransitionEffects::default();
        let payload = match evt {
            DriverEvent::StatusChanged(status) => {
                let Some((p, st_effects)) = self.handle_status_changed(agent_id, status).await?
                else {
                    return Ok((false, None));
                };
                effects = st_effects;
                p
            }
            DriverEvent::ThinkingText { item_id, text } => {
                let now_ms = Utc::now().timestamp_millis();
                if self.slots.with_state_mut(agent_id, |st| {
                    st.telemetry.on_stream_text(&item_id, &text, true, now_ms)
                }) {
                    self.broadcast_live_telemetry(agent_id, now_ms);
                }
                TimelinePayload::AssistantThinking { item_id, text }
            }
            DriverEvent::AssistantText {
                item_id,
                text,
                streaming,
            } => {
                let now_ms = Utc::now().timestamp_millis();
                if self.slots.with_state_mut(agent_id, |st| {
                    st.telemetry
                        .on_stream_text(&item_id, &text, streaming, now_ms)
                }) {
                    self.broadcast_live_telemetry(agent_id, now_ms);
                }
                let already_hit = self.slots.with_state_mut(agent_id, |st| {
                    st.turn_last_assistant_text = if text.len() <= 600 {
                        Some(text.clone())
                    } else {
                        None
                    };
                    st.turn_hit_quota
                });
                if !streaming && !already_hit {
                    let aid_q = agent_id.to_string();
                    if let Ok(Some(ag)) = self.try_store(move |s| s.get_agent(&aid_q)).await
                        && let Some(signal) = orbit_providers::is_assistant_quota_exhaustion_message(
                            ag.provider,
                            &text,
                        )
                    {
                        self.slots.with_state_mut(agent_id, |st| {
                            st.turn_hit_quota = true;
                        });
                        self.handle_provider_quota_signal(agent_id, &ag, &signal)
                            .await;
                    }
                }
                self.handle_assistant_text(agent_id, item_id, text, streaming)
            }
            DriverEvent::ToolCall {
                call_id,
                status,
                detail,
                background_task,
            } => {
                let now_ms = Utc::now().timestamp_millis();
                if self.slots.with_state_mut(agent_id, |st| {
                    st.telemetry
                        .on_tool_call(&call_id, status, background_task.is_some(), now_ms)
                }) {
                    self.broadcast_live_telemetry(agent_id, now_ms);
                }
                self.handle_tool_call(agent_id, call_id, status, detail, background_task)
                    .await
            }
            DriverEvent::PermissionRequest {
                request_id,
                title,
                detail,
                allowed_decisions,
                plan_approval,
            } => {
                let now_ms = Utc::now().timestamp_millis();
                self.slots.with_existing_state_mut(agent_id, |st| {
                    st.telemetry.on_human_gate_entered(now_ms);
                });
                let Some(p) = self
                    .handle_permission_request(
                        agent_id,
                        expected_gen,
                        request_id,
                        title,
                        detail,
                        allowed_decisions,
                        plan_approval,
                        source_shim_gen,
                        source_shim_seq,
                        resolved_turn_id.as_deref(),
                        strict_persist,
                    )
                    .await?
                else {
                    return Ok((false, None));
                };
                p
            }
            DriverEvent::QuestionRequest {
                request_id,
                questions,
            } => {
                let now_ms = Utc::now().timestamp_millis();
                self.slots.with_existing_state_mut(agent_id, |st| {
                    st.telemetry.on_human_gate_entered(now_ms);
                });
                {
                    let gate_lock = self.agent_gate_lock(agent_id).await;
                    let _gate_guard = gate_lock.lock().await;
                    Self::record_pending_request(&self.pending_questions, agent_id, &request_id)
                        .await;
                }
                TimelinePayload::QuestionRequest {
                    request_id,
                    questions: questions as Vec<QuestionItem>,
                }
            }
            DriverEvent::Notice { level, message } => {
                if level == "error" || level == "warning" {
                    tracing::warn!(
                        agent_id = %agent_id,
                        level = %level,
                        notice = %message,
                        "Agent emitted runtime notice"
                    );
                    let aid_q = agent_id.to_string();
                    if let Ok(Some(ag)) = self.try_store(move |s| s.get_agent(&aid_q)).await {
                        let signal = orbit_providers::classify_provider_quota_signal(
                            ag.provider,
                            None,
                            &message,
                            None,
                            None,
                        );
                        if signal.kind == orbit_protocol::QuotaSignalKind::EntitlementExhausted {
                            self.slots.with_state_mut(agent_id, |st| {
                                st.turn_hit_quota = true;
                            });
                            self.handle_provider_quota_signal(agent_id, &ag, &signal)
                                .await;
                        }
                    }
                }
                if (level == "compaction" || level == "compaction_live")
                    && let Some(router) = self.personal_router().await
                    && router.active_router_agent_id().await.as_deref() == Some(agent_id)
                {
                    router.reset_fleet_context_state().await;
                }
                TimelinePayload::Notice { level, message }
            }
            DriverEvent::Exited { code } => {
                let (p, ex_effects) = self.handle_driver_exited(agent_id, code).await;
                effects = ex_effects;
                p
            }
            DriverEvent::NativeTurnBound { .. }
            | DriverEvent::TurnActivated { .. }
            | DriverEvent::ControlOperationSettled { .. }
            | DriverEvent::ControlSettlementFailed { .. }
            | DriverEvent::ControlSettlementCleared { .. }
            | DriverEvent::ShimFrameBegin { .. }
            | DriverEvent::ShimFrameBoundary { .. }
            | DriverEvent::PermissionRouteRegistered { .. }
            | DriverEvent::ReattachFrameConflict { .. }
            | DriverEvent::SessionInitialized { .. }
            | DriverEvent::SessionModelsUpdated { .. }
            | DriverEvent::SessionCommandsUpdated { .. }
            | DriverEvent::SessionTitleUpdated { .. }
            | DriverEvent::ProviderSubagentUpsert(_)
            | DriverEvent::ProviderSubagentTimeline { .. }
            | DriverEvent::ReconcileBackgroundTasks(_)
            | DriverEvent::ContextTelemetry { .. }
            | DriverEvent::TurnUsageProgress { .. }
            | DriverEvent::TurnUsage { .. }
            | DriverEvent::SubagentTurnUsage { .. }
            | DriverEvent::PromptDeliveryUpdated { .. } => unreachable!(),
        };

        // Phase 5: Sanitize, stage/persist timeline event, commit status & post-settlement actions.
        self.finalize_and_persist_timeline_event(
            agent_id,
            expected_gen,
            payload,
            resolved_turn_id,
            strict_persist,
            spill_checkpoint,
            source_shim_seq,
            source_shim_gen,
            effects,
            advance_shim_cursor,
            journal_cleanup,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn handle_control_settlement_event(
        self: &Arc<Self>,
        agent_id: &str,
        expected_gen: u64,
        evt: DriverEvent,
        allow_buffer: bool,
        forced_turn_id: Option<&str>,
        strict_persist: bool,
        spill_checkpoint: Option<&SpillReplayCheckpointArg>,
        source_shim_seq: u64,
        source_shim_gen: &str,
    ) -> anyhow::Result<Option<DriverEvent>> {
        if matches!(
            evt,
            DriverEvent::ShimFrameBegin { .. } | DriverEvent::ShimFrameBoundary { .. }
        ) {
            self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                .await?;
            return Ok(None);
        }
        if let DriverEvent::ControlSettlementFailed {
            op_id,
            rpc_key,
            frame_seq,
            error,
        } = evt
        {
            tracing::warn!(
                agent_id = %agent_id,
                op_id = %op_id,
                rpc_key = %rpc_key,
                frame_seq,
                error = %error,
                "Control-operation SQLite settlement failed; cursor fenced strictly below frame_seq"
            );
            self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                .await?;
            return Ok(None);
        }
        if matches!(evt, DriverEvent::ControlSettlementCleared { .. }) {
            self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                .await?;
            return Ok(None);
        }
        if let DriverEvent::ControlOperationSettled {
            op_id: _,
            applied_mode,
        } = evt
        {
            if let Some(next_mode) = applied_mode {
                if matches!(next_mode, SessionMode::Plan) {
                    self.slots.with_state_mut(agent_id, |st| {
                        st.pre_plan_mode.get_or_insert(SessionMode::Default);
                    });
                } else {
                    self.slots.with_existing_state_mut(agent_id, |st| {
                        st.pre_plan_mode = None;
                    });
                }
            }
            let aid_get = agent_id.to_string();
            if let Ok(Some(updated)) = self.try_store(move |s| s.get_agent(&aid_get)).await {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(updated));
            }
            self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                .await?;
            return Ok(None);
        }
        if let DriverEvent::PermissionRouteRegistered {
            request_id,
            provider_rpc_id_json,
            provider_routing_json,
        } = evt
        {
            self.pending_permission_routes.write().await.insert(
                (agent_id.to_string(), request_id),
                (provider_rpc_id_json, provider_routing_json),
            );
            self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                .await?;
            return Ok(None);
        }
        if let DriverEvent::ReattachFrameConflict {
            conflict_seq,
            shim_generation_id,
            shim_instance_id,
            journal_sha256,
            live_sha256,
            live_is_authoritative,
            message,
        } = evt
        {
            // R29-01 / R29-02 / R29-03 / R30-01 / R30-02 / R30-03: Abort any in-flight atomic
            // rebuild for this agent, latch cursor + conflict persistence fence + finalization
            // guards, persist exact `(conflict_seq, expected_frame_sha256, rejected_frame_sha256,
            // reconcile_after_shim_seq)`, and strictly propagate any SQLite write failure!
            let aborted_rebuild_tid = self.abort_gap_rebuilds_for_agent(agent_id);
            let persisted_cur_live = {
                let live_guard = self.live_agents.read().await;
                if let Some(entry) = live_guard.get(agent_id) {
                    entry.persist_error_latched.store(true, Ordering::Release);
                    entry.persisted_shim_seq.load(Ordering::Acquire)
                } else {
                    0
                }
            };
            let resolved_tid = {
                let from_forced = forced_turn_id
                    .filter(|s| !s.trim().is_empty())
                    .map(ToOwned::to_owned);
                let from_live = {
                    let tr = self.unfinalized_prompts.read().await;
                    tr.current_live_turn_by_agent
                        .get(agent_id)
                        .cloned()
                        .or_else(|| tr.active_turn_by_agent.get(agent_id).cloned())
                };
                let candidate = from_forced.or(from_live).or(aborted_rebuild_tid);
                if let Some(t) = candidate.filter(|s| !s.trim().is_empty()) {
                    t
                } else {
                    let aid_lk = agent_id.to_string();
                    self.try_store(move |s| -> anyhow::Result<Option<String>> {
                        if let Some(d) = s
                            .list_delivered_pending_prompt_dispatches(&aid_lk)
                            .unwrap_or_default()
                            .into_iter()
                            .last()
                        {
                            return Ok(Some(d.turn_id));
                        }
                        if let Some(u) = s
                            .list_unverified_pending_prompt_dispatches(&aid_lk)
                            .unwrap_or_default()
                            .into_iter()
                            .last()
                        {
                            return Ok(Some(u.turn_id));
                        }
                        if let Some(ag) = s.get_agent(&aid_lk)?
                            && let Some(t) = s.infer_reattach_active_turn_id(&aid_lk, &ag.status)
                        {
                            return Ok(Some(t));
                        }
                        Ok(None)
                    })
                    .await
                    .ok()
                    .flatten()
                    .unwrap_or_default()
                }
            };
            let eff_gen = if !shim_generation_id.trim().is_empty() {
                shim_generation_id.trim().to_string()
            } else {
                source_shim_gen.to_string()
            };
            let eff_inst = if !shim_instance_id.trim().is_empty() {
                shim_instance_id.trim().to_string()
            } else {
                self.live_shim_instance_id(agent_id).await
            };
            let seq_mark = conflict_seq.max(1);
            {
                let latch_key = resolved_tid.clone();
                self.slots.with_state_mut(agent_id, |st| {
                    st.failed_persist_turns.insert(latch_key.clone());
                    st.gap_incomplete_turns.insert(latch_key.clone());
                    if !latch_key.trim().is_empty() {
                        st.conflict_blocked_turns
                            .entry(latch_key)
                            .and_modify(|f| {
                                f.block_from_shim_seq = f.block_from_shim_seq.min(seq_mark);
                            })
                            .or_insert(ConflictTurnFence {
                                shim_generation_id: eff_gen.clone(),
                                block_from_shim_seq: seq_mark,
                            });
                    }
                });
            }
            if !resolved_tid.trim().is_empty() {
                let aid_cur_q = agent_id.to_string();
                let gen_cur_q = eff_gen.clone();
                let tid_cur_q = resolved_tid.clone();
                let (db_cur, open_segs_for_tid) = self
                    .with_store(move |s| {
                        let cur = s.get_agent_shim_cursor(&aid_cur_q).unwrap_or(0);
                        let segs = s
                            .list_open_streaming_assistant_segments_by_turn(&aid_cur_q, &gen_cur_q)
                            .remove(&tid_cur_q)
                            .unwrap_or_default();
                        (cur, segs)
                    })
                    .await
                    .unwrap_or((0, Vec::new()));
                let reconcile_after = db_cur
                    .max(persisted_cur_live)
                    .min(seq_mark.saturating_sub(1));
                let confirmed_open_segment = open_segs_for_tid
                    .iter()
                    .rev()
                    .find(|seg| {
                        if seg.item_id.trim().is_empty() || seg.text.is_empty() {
                            return false;
                        }
                        let same_gen =
                            seg.source_shim_gen.is_empty() || seg.source_shim_gen == eff_gen;
                        same_gen
                            && seg.source_shim_seq > 0
                            && seg.source_shim_seq <= reconcile_after
                            && seg.source_shim_seq < seq_mark
                    })
                    .map(|seg| {
                        let eff_first = if seg.first_source_shim_seq > 0 {
                            seg.first_source_shim_seq
                        } else {
                            seg.source_shim_seq
                        };
                        orbit_store::ConfirmedOpenSegmentSnapshot {
                            item_id: seg.item_id.clone(),
                            timeline_seq: seg.timeline_seq,
                            segment_index: parse_turn_segment_step(&seg.item_id, &resolved_tid),
                            item_kind: "assistant_message".into(),
                            confirmed_text: seg.text.clone(),
                            confirmed_shim_seq: seg.source_shim_seq,
                            first_source_shim_seq: eff_first,
                        }
                    });
                let j_opt = journal_sha256
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                let l_opt = live_sha256
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                let (expected_frame_sha256, rejected_frame_sha256) = if live_is_authoritative {
                    (l_opt.clone(), j_opt.clone())
                } else {
                    let mut disputed: Vec<String> = Vec::new();
                    if let Some(j) = j_opt.clone() {
                        disputed.push(j);
                    }
                    if let Some(l) = l_opt.clone()
                        && !disputed.contains(&l)
                    {
                        disputed.push(l);
                    }
                    (None, (!disputed.is_empty()).then(|| disputed.join(",")))
                };
                let reason = match (j_opt, l_opt) {
                    (Some(j_sha), Some(l_sha)) => format!(
                        "conflict at seq {seq_mark}: {message} [journal_sha256={j_sha}, live_sha256={l_sha}]"
                    ),
                    _ => format!("conflict at seq {seq_mark}: {message}"),
                };
                let gap_rec = orbit_store::StoredTurnFrameGap {
                    agent_id: agent_id.to_string(),
                    turn_id: resolved_tid,
                    shim_generation_id: eff_gen,
                    shim_instance_id: eff_inst,
                    gap_start_seq: seq_mark,
                    gap_end_seq: seq_mark,
                    reason,
                    expected_frame_sha256,
                    rejected_frame_sha256,
                    reconcile_after_shim_seq: reconcile_after,
                    confirmed_open_segment: orbit_store::GapOpenSegmentSnapshotState::from_option(
                        confirmed_open_segment,
                    ),
                };
                // R29-02: NEVER swallow SQLite write failure for `unrecovered_turn_frame_gaps`!
                self.try_store(move |s| s.record_unrecovered_turn_frame_gap(&gap_rec))
                    .await?;
            }
            self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                .await?;
            return Ok(None);
        }
        if let DriverEvent::TurnActivated {
            turn_id,
            message_id,
        } = evt
        {
            self.try_commit_any_ready_gap_rebuilds(
                agent_id,
                source_shim_seq,
                expected_gen,
                Some(&turn_id),
            )
            .await?;
            if allow_buffer {
                let spill_dir = self.spill_dir();
                // R24-02 defense-in-depth: if this `TurnActivated` corresponds to a late
                // activation NOT already in `awaiting_ack`/`sent` and the surviving shim's
                // `WriteIdempotencyLedger` explicitly reports `InFlight` or `Failed`, refuse to
                // promote `'prepared' -> 'delivered'` or switch active turn!
                let blocked_by_shim_ledger = if let Some(ref mid) = message_id {
                    let already_local = {
                        let tracker = self.unfinalized_prompts.read().await;
                        let k = (agent_id.to_string(), mid.clone());
                        tracker.awaiting_ack.contains_key(&k)
                            || tracker.sent.contains_key(&k)
                            || tracker.is_finalized(agent_id, mid)
                    };
                    if !already_local
                        && self
                            .live_agents
                            .read()
                            .await
                            .get(agent_id)
                            .is_some_and(|e| !e.shim_generation_id.trim().is_empty())
                        && let Some(wres) = self
                            .query_agent_shim_write_status(agent_id, std::slice::from_ref(mid))
                            .await
                        && wres.supported
                    {
                        wres.entries.into_iter().any(|e| {
                            e.idempotency_key == *mid
                                && matches!(
                                    e.status,
                                    orbit_shim::ShimWriteStatus::InFlight { .. }
                                        | orbit_shim::ShimWriteStatus::Failed { .. }
                                )
                        })
                    } else {
                        false
                    }
                } else {
                    false
                };
                if blocked_by_shim_ledger {
                    tracing::warn!(
                        agent_id = %agent_id,
                        turn_id = %turn_id,
                        message_id = ?message_id,
                        "Refusing late TurnActivated promotion while surviving shim ledger reports InFlight/Failed (R24-02)"
                    );
                    self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                        .await?;
                    return Ok(None);
                }
                let tel_now_ms = Utc::now().timestamp_millis();
                self.slots.with_state_mut(agent_id, |st| {
                    st.telemetry
                        .on_turn_started(tel_now_ms, Some(&turn_id), None);
                });
                let need_late_unfinalized_lookup = {
                    let mut tracker = self.unfinalized_prompts.write().await;
                    tracker.activate_turn_from_event_stream(
                        agent_id,
                        &turn_id,
                        message_id.as_deref(),
                        &spill_dir,
                    );
                    message_id.as_deref().is_some_and(|mid| {
                        let k = (agent_id.to_string(), mid.to_string());
                        !tracker.sent.contains_key(&k) && !tracker.is_finalized(agent_id, mid)
                    })
                };
                let aid_rcpt = agent_id.to_string();
                let tid_rcpt = turn_id.clone();
                let mid_rcpt = message_id.clone();
                let res = self
                    .try_store(
                        move |s| -> anyhow::Result<(
                            bool,
                            Option<orbit_store::StoredPendingPromptDispatch>,
                        )> {
                            // R23-01: When a timed-out prompt (`WriteAckTimedOut`) later delivers
                            // and the peer starts replying BEFORE the client retries, `awaiting_ack`
                            // was already cleared on timeout while `pending_prompt_dispatches` still
                            // holds the unfinalized row and `UserPrompt` is not yet in SQLite.
                            // Re-register `(agent_id, turn_id)` in `unfinalized_prompts` BEFORE
                            // reading the next event so all early reply chunks buffer cleanly behind
                            // the pending `UserPrompt(turn_id)`.
                            let late_unfinalized_row = if need_late_unfinalized_lookup
                                && let Some(ref mid) = mid_rcpt
                                && !s.has_user_prompt_message_id(&aid_rcpt, mid).unwrap_or(true)
                            {
                                s.get_pending_prompt_dispatch(&aid_rcpt, mid)
                                    .ok()
                                    .flatten()
                                    .filter(|r| r.turn_id == tid_rcpt)
                            } else {
                                None
                            };
                            // R18-05: Only acknowledge to the surviving shim when SQLite actually
                            // confirmed no `'prepared'` row failed to promote to `'delivered'`.
                            let dispatch_persisted = s
                                .mark_pending_prompt_dispatch_delivered_by_turn(
                                    &aid_rcpt, &tid_rcpt,
                                )
                                .is_ok();
                            s.mark_driver_deferred_prompt_activated(
                                &aid_rcpt,
                                mid_rcpt.as_deref(),
                                &tid_rcpt,
                            )?;
                            Ok((dispatch_persisted, late_unfinalized_row))
                        },
                    )
                    .await;
                let (dispatch_persisted, late_unfinalized_row) = match res {
                    Ok(pair) => pair,
                    Err(err) => {
                        if strict_persist {
                            return Err(err);
                        }
                        (false, None)
                    }
                };
                if let Some(row) = late_unfinalized_row {
                    let row_for_finalize = {
                        let mut tracker = self.unfinalized_prompts.write().await;
                        let k = (agent_id.to_string(), row.message_id.clone());
                        if !tracker.sent.contains_key(&k)
                            && !tracker.is_finalized(agent_id, &row.message_id)
                        {
                            let row_clone = row.clone();
                            tracker.register_dispatched(
                                agent_id,
                                &row.message_id,
                                UnfinalizedSentPrompt {
                                    turn_id: row.turn_id,
                                    visible_text: row.visible_text,
                                    badges: row.badges,
                                    tree_oid: row.tree_oid,
                                    deferred_driver_prompt: None,
                                },
                                true,
                            );
                            Some(row_clone)
                        } else {
                            tracker.note_turn_started(agent_id, &turn_id);
                            None
                        }
                    };
                    if let Some(row_to_finalize) = row_for_finalize {
                        // Spawn autonomous Phase C1 -> C2 -> C3 finalization off `ingest_task`
                        // so a timed-out prompt that later delivers never black-holes its reply
                        // events in `unfinalized_prompts.buffered_events` waiting forever for a
                        // manual client retry.
                        self.spawn_finalize_late_confirmed_prompt(
                            agent_id.to_string(),
                            row_to_finalize,
                        );
                    }
                }
                if dispatch_persisted && let Some(mid_ack) = message_id {
                    self.ack_shim_dispatched_best_effort(agent_id, vec![mid_ack])
                        .await;
                }
            }
            self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                .await?;
            return Ok(None);
        }

        Ok(Some(evt))
    }

    #[allow(clippy::too_many_arguments)]
    async fn buffer_or_resolve_live_turn(
        self: &Arc<Self>,
        agent_id: &str,
        expected_gen: u64,
        mut evt: DriverEvent,
        allow_buffer: bool,
        forced_turn_id: Option<String>,
        source_shim_seq: u64,
        source_shim_gen: &str,
    ) -> anyhow::Result<Option<(DriverEvent, Option<String>)>> {
        let explicit_turn_id = match &evt {
            DriverEvent::StatusChanged(
                AgentStatus::Running { turn_id }
                | AgentStatus::AwaitingPermission { turn_id, .. }
                | AgentStatus::AutonomousWakeup { turn_id, .. },
            ) => Some(turn_id.clone()),
            DriverEvent::NativeTurnBound { turn_id, .. }
            | DriverEvent::PromptDeliveryUpdated { turn_id, .. } => Some(turn_id.clone()),
            _ => None,
        };
        if allow_buffer {
            // Receiver-side receipt promotion (R8-01): if the live driver emits an EXPLICIT
            // turn-bearing lifecycle or delivery event, best-effort promote any matching
            // unverified `pending_prompt_dispatches` row for `(agent_id, turn_id)` to `'delivered'`.
            if let Some(ref tid) = explicit_turn_id
                && matches!(
                    &evt,
                    DriverEvent::StatusChanged(
                        AgentStatus::Running { .. } | AgentStatus::AutonomousWakeup { .. }
                    ) | DriverEvent::PromptDeliveryUpdated {
                        status: AgentMessageDeliveryStatus::Dispatched
                            | AgentMessageDeliveryStatus::Settled,
                        ..
                    }
                )
            {
                let aid_rcpt = agent_id.to_string();
                let tid_rcpt = tid.clone();
                let _ = self
                    .with_store(move |s| {
                        let _ =
                            s.mark_pending_prompt_dispatch_delivered_by_turn(&aid_rcpt, &tid_rcpt);
                    })
                    .await;
            }
            let spill_dir = self.spill_dir();
            let mut pending_evt = Some(evt);
            loop {
                let mut tracker = self.unfinalized_prompts.write().await;
                // Happens-before barrier (R10-01): promote ONLY commands whose driver receive loop
                // has ALREADY executed `PromptDeliveryReceipt::acknowledge` (`acked == true`).
                // Commands still unread in `cmd_tx` keep `acked == false` so the previous active
                // turn A retains 100% ownership of live events (`AssistantText`, `QuestionRequest`,
                // etc.) until B is actually dequeued.
                tracker.promote_acked_awaiting_prompts(agent_id);
                if let Some(DriverEvent::PromptDeliveryUpdated { message_ids, .. }) =
                    pending_evt.as_ref()
                    && message_ids.len() == 1
                {
                    let steer_key = (agent_id.to_string(), message_ids[0].clone());
                    // `acknowledge_without_activating` (used by native mid-turn steers) and
                    // `acknowledge_deferred_in_queue` both set `barrier_emitted = true` without
                    // emitting `DriverEvent::TurnActivated`. Promote solely on `acked == true` so
                    // `PromptDeliveryUpdated` winning the race against `confirm_awaiting_ack`
                    // still buffers behind its own unfinalized `UserPrompt` without switching
                    // `active_turn_by_agent`.
                    let should_promote_mid_turn = tracker
                        .awaiting_ack
                        .get(&steer_key)
                        .is_some_and(|entry| entry.acked.load(Ordering::Acquire));
                    if should_promote_mid_turn
                        && let Some(awaiting) = tracker.awaiting_ack.remove(&steer_key)
                    {
                        tracker.register_dispatched(agent_id, &steer_key.1, awaiting.prompt, false);
                    }
                }
                if let Some(ref tid) = explicit_turn_id
                    && matches!(
                        pending_evt.as_ref(),
                        Some(DriverEvent::StatusChanged(
                            AgentStatus::Running { .. } | AgentStatus::AutonomousWakeup { .. }
                        ))
                    )
                {
                    tracker.note_turn_started(agent_id, tid);
                }
                let should_buf = pending_evt
                    .as_ref()
                    .is_some_and(Self::should_buffer_event_until_prompt_finalized)
                    && tracker.has_unfinalized_for_agent(agent_id);
                if should_buf {
                    let target_turn_id = explicit_turn_id
                        .clone()
                        .or_else(|| tracker.active_turn_by_agent.get(agent_id).cloned());
                    // Native mid-turn steers emit `PromptDeliveryUpdated` under the
                    // running turn's `turn_id` while the steer's own `UserPrompt` is
                    // still unfinalized under its distinct dispatch `turn_id`. Buffer it
                    // behind that unfinalized prompt first so `UserPrompt` commits strictly
                    // before `AgentMessageDeliveryUpdated` (preventing tail-window slicing
                    // from dropping the delivery binding while keeping the prompt).
                    let steer_prompt_binding =
                        if let Some(DriverEvent::PromptDeliveryUpdated { message_ids, .. }) =
                            pending_evt.as_ref()
                            && message_ids.len() == 1
                            && let Some(sent) = tracker
                                .sent
                                .get(&(agent_id.to_string(), message_ids[0].clone()))
                            && tracker
                                .unfinalized_turns
                                .get(&(agent_id.to_string(), sent.turn_id.clone()))
                                .is_some_and(|mid| mid == &message_ids[0])
                        {
                            Some((sent.turn_id.clone(), message_ids[0].clone()))
                        } else {
                            None
                        };
                    let buffered_binding = steer_prompt_binding.or_else(|| {
                        target_turn_id.and_then(|tid| {
                            tracker
                                .unfinalized_turns
                                .get(&(agent_id.to_string(), tid.clone()))
                                .cloned()
                                .map(|msg_id| (tid, msg_id))
                        })
                    });
                    if let Some((tid, msg_id_for_turn)) = buffered_binding {
                        if self.conflict_fence_blocks_event(
                            agent_id,
                            &tid,
                            source_shim_seq,
                            source_shim_gen,
                        ) && !matches!(
                            pending_evt.as_ref(),
                            Some(
                                DriverEvent::StatusChanged(_)
                                    | DriverEvent::Exited { .. }
                                    | DriverEvent::ReattachFrameConflict { .. }
                            )
                        ) {
                            drop(tracker);
                            return Ok(None);
                        }
                        let Some(ev_to_push) = pending_evt.take() else {
                            return Ok(None);
                        };
                        let buf = tracker
                            .buffered_events
                            .entry((agent_id.to_string(), tid.clone()))
                            .or_default();
                        match UnfinalizedPromptTracker::push_buffered_event(
                            buf,
                            &spill_dir,
                            agent_id,
                            &msg_id_for_turn,
                            &tid,
                            expected_gen,
                            source_shim_seq,
                            source_shim_gen,
                            ev_to_push,
                        ) {
                            BufferPushOutcome::Buffered => {
                                // R12-03: Whenever disk spill append failed and parked events in
                                // `pending_spill`, best-effort mirror the tail into SQLite
                                // `pending_turn_replay_tail` immediately so even a crash before the
                                // first flush recovers 100% of events without tail loss!
                                let sqlite_fallback = if !buf.pending_spill.is_empty() {
                                    let det_man =
                                        spill_manifest_path(&spill_dir, agent_id, &msg_id_for_turn);
                                    buf.snapshot_unflushed_tail_records(&det_man).ok()
                                } else {
                                    None
                                };
                                drop(tracker);
                                if let Some((req_count, recs)) = sqlite_fallback
                                    && (req_count > 0 || !recs.is_empty())
                                {
                                    #[cfg(test)]
                                    {
                                        let barrier =
                                            self.fallback_tail_write_barrier.read().await.clone();
                                        if let Some(b) = barrier {
                                            b.wait().await;
                                            b.wait().await;
                                        }
                                    }
                                    let aid_fb = agent_id.to_string();
                                    let mid_fb = msg_id_for_turn.clone();
                                    let tid_fb = tid.clone();
                                    let _ = self
                                        .try_store(move |s| {
                                            s.persist_turn_replay_tail_fallback(
                                                &aid_fb, &mid_fb, &tid_fb, req_count, &recs,
                                            )
                                        })
                                        .await;
                                }
                                return Ok(None);
                            }
                            BufferPushOutcome::FullNeedsBackpressure(returned_evt) => {
                                pending_evt = Some(*returned_evt);
                                drop(tracker);
                                tokio::time::sleep(Duration::from_millis(25)).await;
                                if self.current_generation(agent_id).await != expected_gen {
                                    return Ok(None);
                                }
                                continue;
                            }
                        }
                    }
                }
                break;
            }
            let Some(evt_unwrapped) = pending_evt else {
                return Ok(None);
            };
            evt = evt_unwrapped;
        }
        let is_session_close_evt = matches!(
            &evt,
            DriverEvent::StatusChanged(AgentStatus::Closed) | DriverEvent::Exited { .. }
        );
        let resolved_turn_id = if is_session_close_evt {
            if allow_buffer {
                self.unfinalized_prompts
                    .write()
                    .await
                    .clear_live_turn(agent_id);
                // R15-01: When the underlying shim/session itself exits or closes, its in-memory
                // driver queues were dropped; clear stale `driver_deferred_prompts` so a later
                // session cannot resurrect prompts from the exited process.
                let aid_clr = agent_id.to_string();
                let _ = self
                    .try_store(move |s| s.clear_driver_deferred_prompts(&aid_clr))
                    .await;
            }
            None
        } else {
            match forced_turn_id.or(explicit_turn_id) {
                Some(tid) => Some(tid),
                None => self
                    .unfinalized_prompts
                    .read()
                    .await
                    .current_live_turn_by_agent
                    .get(agent_id)
                    .cloned(),
            }
        };

        Ok(Some((evt, resolved_turn_id)))
    }

    #[allow(clippy::too_many_arguments)]
    fn spawn_record_usage_entry(
        &self,
        agent_id: &str,
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_write_tokens: u64,
        last_call_prompt_tokens: Option<u64>,
        reported_cost_usd: Option<f64>,
        metrics: Option<orbit_store::TurnTimingMetrics>,
        model: Option<String>,
        recorded_at_ms: i64,
        settled_turn_at_ms: Option<i64>,
        log_label: &'static str,
    ) {
        let store_bg = Arc::clone(&self.store);
        let aid_bg = agent_id.to_string();
        let home = self.home_dir.clone();
        let broadcast = self.broadcast_tx.clone();
        let slots_bg = Arc::clone(&self.slots);
        tokio::task::spawn_blocking(move || {
            if let Ok(Some(ag)) = store_bg.get_agent(&aid_bg) {
                let provider_slug = ag.provider.slug().to_string();
                let effective_model = model
                    .as_deref()
                    .filter(|m| !m.trim().is_empty())
                    .or(ag.model.as_deref())
                    .filter(|m| !m.trim().is_empty())
                    .unwrap_or(&provider_slug)
                    .to_string();
                let (estimated_cost_usd, cache_savings_usd) = crate::usage::estimate_at(
                    Some(&home),
                    &provider_slug,
                    &effective_model,
                    [
                        input_tokens,
                        output_tokens,
                        cache_read_tokens,
                        cache_write_tokens,
                    ],
                    last_call_prompt_tokens.unwrap_or(input_tokens),
                );
                let (final_cost_usd, cost_is_official) = match reported_cost_usd {
                    Some(c) if c.is_finite() && c >= 0.0 => (c, true),
                    _ => (estimated_cost_usd, false),
                };
                let persisted_metrics = metrics.map(|mut m| {
                    m.cost_is_official = cost_is_official;
                    m
                });
                let account_slot_id = ag.account_slot_id().map(ToOwned::to_owned);
                let entry = orbit_protocol::UsageLedgerEntry {
                    id: format!("ul_{}", Uuid::new_v4().simple()),
                    agent_id: aid_bg.clone(),
                    workspace_cwd: ag.cwd,
                    provider: provider_slug.clone(),
                    account_slot_id,
                    model: effective_model.clone(),
                    input_tokens,
                    output_tokens,
                    cache_read_tokens,
                    cache_write_tokens,
                    estimated_cost_usd: final_cost_usd,
                    cache_savings_usd,
                    recorded_at_ms,
                };
                if let Err(err) = crate::usage::record_cost_with_metrics(
                    &store_bg,
                    &home,
                    &entry,
                    persisted_metrics.as_ref(),
                    &broadcast,
                ) {
                    tracing::warn!(%err, "{log_label}");
                    return;
                }
                if let Ok((totals, rev)) = store_bg.session_telemetry_totals_with_rev(&aid_bg) {
                    let telemetry_snap = slots_bg.with_existing_state_mut(&aid_bg, |st| {
                        if let Some(settled_at_ms) = settled_turn_at_ms {
                            st.telemetry.apply_settled_cost(
                                settled_at_ms,
                                final_cost_usd,
                                cost_is_official,
                                Some(effective_model.clone()),
                            );
                        }
                        st.telemetry_provider_slug = Some(provider_slug.clone());
                        st.telemetry_fallback_model = Some(effective_model.clone());
                        super::telemetry::apply_cached_telemetry_totals(st, totals.clone(), rev);
                        super::telemetry::assemble_telemetry_snapshot(
                            &aid_bg,
                            Some(st),
                            None,
                            None,
                            recorded_at_ms,
                        )
                    });
                    if let Some(snap) = telemetry_snap
                        && broadcast.receiver_count() > 0
                    {
                        let _ = broadcast.send(DaemonBroadcast::SessionTelemetryUpdated(snap));
                    }
                }
            }
        });
    }

    async fn handle_usage_and_meta_event(
        self: &Arc<Self>,
        agent_id: &str,
        evt: DriverEvent,
        resolved_turn_id: Option<&str>,
        strict_persist: bool,
        spill_checkpoint: Option<&SpillReplayCheckpointArg>,
    ) -> anyhow::Result<Option<DriverEvent>> {
        match evt {
            DriverEvent::SessionInitialized {
                persistence_ref,
                model,
            } => {
                let aid = agent_id.to_string();
                let normalized_model = model
                    .map(|m| m.trim().to_string())
                    .filter(|m| !m.is_empty());
                let live_sgen = {
                    let live = self.live_agents.read().await;
                    live.get(agent_id)
                        .map(|entry| entry.shim_generation_id.clone())
                };
                if let Ok(Some(updated)) = self
                    .with_store(move |s| {
                        let _ = s.set_persistence_ref(&aid, &persistence_ref);
                        let has_applied_model_ctrl = live_sgen.as_deref().is_some_and(|sgen| {
                            s.has_applied_shim_control_op_for_field(&aid, sgen, "model")
                                .unwrap_or(false)
                        });
                        if !has_applied_model_ctrl
                            && let Some(ref m) = normalized_model
                            && let Ok(Some(mut ag)) = s.get_agent(&aid)
                            && ag.model.as_deref() != Some(m.as_str())
                        {
                            ag.model = Some(m.clone());
                            let _ = s.upsert_agent(&ag, Some(&persistence_ref));
                            return Some(ag);
                        }
                        None
                    })
                    .await
                {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
                self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                    .await?;
                Ok(None)
            }
            DriverEvent::SessionModelsUpdated { models } => {
                if !models.is_empty() {
                    let aid_models = agent_id.to_string();
                    if let Ok(Some(acp_id)) = self
                        .with_store(move |s| {
                            let ag = s.get_agent(&aid_models).ok().flatten()?;
                            if ag.provider == ProviderKind::Acp {
                                ag.acp_agent_id
                            } else {
                                None
                            }
                        })
                        .await
                    {
                        let home = self.home_dir.clone();
                        let models_clone = models.clone();
                        let acp_id_clone = acp_id.clone();
                        let saved = tokio::task::spawn_blocking(move || {
                            if let Err(err) = orbit_providers::save_acp_agent_models(
                                &home,
                                &acp_id_clone,
                                &models_clone,
                            ) {
                                tracing::warn!(
                                    acp_agent_id = %acp_id_clone,
                                    %err,
                                    "Failed to cache ACP available models"
                                );
                                return None;
                            }
                            Some(orbit_providers::list_acp_agents(&home))
                        })
                        .await
                        .ok()
                        .flatten();
                        if let Some(updated_agents) = saved {
                            let _ = self
                                .broadcast_tx
                                .send(DaemonBroadcast::AcpAgentsUpdated(updated_agents));
                        }
                    }
                }
                self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                    .await?;
                Ok(None)
            }
            DriverEvent::SessionCommandsUpdated { commands } => {
                if !commands.is_empty() {
                    let capped: Vec<orbit_protocol::ProviderSlashCommand> =
                        commands.into_iter().take(64).collect();
                    if let Ok(encoded) = serde_json::to_string(&capped)
                        && encoded.len() <= 16 * 1024
                    {
                        let aid_cmds = agent_id.to_string();
                        if let Ok(Some(updated)) = self
                            .with_store(move |s| {
                                s.set_agent_system_label(
                                    &aid_cmds,
                                    orbit_protocol::LABEL_PROVIDER_SLASH_COMMANDS,
                                    Some(&encoded),
                                )
                                .ok()
                                .flatten()
                            })
                            .await
                        {
                            let _ = self
                                .broadcast_tx
                                .send(DaemonBroadcast::AgentUpdated(updated));
                        }
                    }
                }
                self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                    .await?;
                Ok(None)
            }
            DriverEvent::SessionTitleUpdated { title } => {
                let clean_title: String = title
                    .split_whitespace()
                    .collect::<Vec<_>>()
                    .join(" ")
                    .chars()
                    .take(120)
                    .collect();
                if clean_title.is_empty() {
                    self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                        .await?;
                    return Ok(None);
                }
                let aid_title = agent_id.to_string();
                if let Ok(Some((updated_ag, updated_ws))) = self
                    .with_store(move |s| {
                        let ag = s.get_agent(&aid_title).ok().flatten()?;
                        if ag.labels.get("orbit.title_locked").map(String::as_str) == Some("1")
                            || ag.title == clean_title
                        {
                            return None;
                        }
                        let old_title = ag.title.clone();
                        let mut labels_patch = HashMap::new();
                        // Mark title source as provider-generated WITHOUT setting `orbit.auto_named = "1"`
                        // so Turn-1 semantic organizer still runs to synthesize `handle` + `task_summary`.
                        labels_patch.insert(
                            crate::workspace_organizer::LABEL_TITLE_SOURCE.to_string(),
                            "provider".to_string(),
                        );
                        // Immediately refine provisional handle from the concise provider title when
                        // handle is unlocked and semantic summary hasn't finalized yet (recording old
                        // handle in `orbit.handle_aliases` atomically inside `update_agent_fields`).
                        let handle_locked =
                            crate::workspace_organizer::is_handle_locked(&ag.labels);
                        let provisional_handle = if !handle_locked
                            && ag
                                .task_summary
                                .as_deref()
                                .map(str::trim)
                                .unwrap_or("")
                                .is_empty()
                        {
                            let peers: Vec<AgentSummary> = s
                                .list_agents_filtered(Some(&ag.workspace_id), false, false, None)
                                .unwrap_or_default()
                                .into_iter()
                                .filter(|p| p.agent_id != aid_title)
                                .collect();
                            crate::workspace_cluster::derive_semantic_handle_from_prompt(
                                &clean_title,
                            )
                            .map(|h| {
                                crate::workspace_cluster::allocate_unique_handle(
                                    Some(&h),
                                    ag.provider,
                                    None,
                                    None,
                                    &peers,
                                )
                            })
                        } else {
                            None
                        };
                        s.update_agent_fields(
                            &aid_title,
                            Some(&clean_title),
                            None,
                            None,
                            None,
                            Some(&labels_patch),
                            provisional_handle.as_deref(),
                            None,
                            None,
                        )
                        .ok()?;
                        // Keep standalone (non-curated) workspace title aligned so promotion never
                        // inherits the old raw prompt prefix.
                        let updated_ws = if let Ok(Some(ws)) = s.get_workspace(&ag.workspace_id)
                            && !ws.is_curated
                            && !ws.title_locked
                            && ws.title == old_title
                        {
                            s.update_workspace_goal(
                                &ws.workspace_id,
                                Some(&clean_title),
                                None,
                                None,
                                None,
                            )
                            .ok()
                            .flatten()
                        } else {
                            None
                        };
                        let updated_ag = s.get_agent(&aid_title).ok().flatten()?;
                        Some((updated_ag, updated_ws))
                    })
                    .await
                {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated_ag));
                    if let Some(ws) = updated_ws {
                        let _ = self
                            .broadcast_tx
                            .send(DaemonBroadcast::WorkspaceUpdated(ws));
                    }
                }
                self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                    .await?;
                Ok(None)
            }
            DriverEvent::ProviderSubagentUpsert(desc) => {
                let parent_id = desc.parent_agent_id.clone();
                let is_settled = desc.status != orbit_protocol::ProviderSubagentStatus::Running;
                let desc_db = desc.clone();
                let aid = agent_id.to_string();
                let cp_opt = spill_checkpoint.cloned();
                match self
                    .try_store(move |s| -> anyhow::Result<bool> {
                        if let Some(ref cp) = cp_opt {
                            Ok(s.upsert_provider_subagent_with_replay_checkpoint(
                                &desc_db,
                                &aid,
                                &cp.message_id,
                                &cp.turn_id,
                                cp.spill_index,
                                cp.next_byte_offset,
                            )?)
                        } else {
                            s.upsert_provider_subagent(&desc_db)?;
                            Ok(true)
                        }
                    })
                    .await
                {
                    Ok(true) => {
                        let _ = self
                            .broadcast_tx
                            .send(DaemonBroadcast::ProviderSubagentUpdated(desc));
                        if is_settled {
                            if let Some(timers) = self.conditional_timers().await {
                                let all_settled =
                                    self.are_all_subagents_settled_async(&parent_id).await;
                                timers
                                    .notify_subagent_settled(&parent_id, all_settled)
                                    .await;
                            }
                            self.on_async_dependency_settled(&parent_id).await;
                        } else {
                            self.refresh_agent_async_work_flag(&parent_id).await;
                        }
                    }
                    Ok(false) => {}
                    Err(err) if strict_persist => return Err(err),
                    Err(_) => {}
                }
                Ok(None)
            }
            DriverEvent::ProviderSubagentTimeline {
                subagent_id,
                mut payload,
                dedupe_key,
            } => {
                sanitize_timeline_payload(&mut payload);
                let aid = agent_id.to_string();
                let cp_opt = spill_checkpoint.cloned();
                match self
                    .try_store(
                        move |s| -> anyhow::Result<
                            Option<(orbit_protocol::ProviderSubagentEvent, bool)>,
                        > {
                            if let Some(ref cp) = cp_opt {
                                Ok(
                                    s.append_provider_subagent_timeline_event_with_replay_checkpoint_and_key(
                                        &aid,
                                        &subagent_id,
                                        payload,
                                        dedupe_key.as_deref(),
                                        &cp.message_id,
                                        &cp.turn_id,
                                        cp.spill_index,
                                        cp.next_byte_offset,
                                    )?,
                                )
                            } else {
                                Ok(Some(s.append_provider_subagent_event_upsert_with_key(
                                    &aid,
                                    &subagent_id,
                                    payload,
                                    dedupe_key.as_deref(),
                                )?))
                            }
                        },
                    )
                    .await
                {
                    Ok(Some((saved, true))) => {
                        let _ = self
                            .broadcast_tx
                            .send(DaemonBroadcast::ProviderSubagentTimelineLive(saved.into()));
                    }
                    Ok(_) => {}
                    Err(err) if strict_persist => return Err(err),
                    Err(_) => {}
                }
                Ok(None)
            }
            DriverEvent::ReconcileBackgroundTasks(settlements) => {
                let aid = agent_id.to_string();
                let cp_opt = spill_checkpoint.cloned();
                match self
                    .try_store(move |s| -> anyhow::Result<Option<AgentSummary>> {
                        let updated = if let Some(ref cp) = cp_opt {
                            s.settle_timeline_tool_calls_in_place_with_replay_checkpoint(
                                &aid,
                                &settlements,
                                &cp.message_id,
                                &cp.turn_id,
                                cp.spill_index,
                                cp.next_byte_offset,
                            )?
                        } else {
                            s.settle_timeline_tool_calls_in_place(&aid, &settlements)?
                        };
                        Ok(if updated > 0 {
                            s.get_agent(&aid).ok().flatten()
                        } else {
                            None
                        })
                    })
                    .await
                {
                    Ok(Some(ag)) => {
                        let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
                        self.on_async_dependency_settled(agent_id).await;
                    }
                    Ok(None) => {}
                    Err(err) if strict_persist => return Err(err),
                    Err(_) => {}
                }
                Ok(None)
            }
            DriverEvent::ContextTelemetry {
                prompt_tokens,
                context_window_tokens,
            } => {
                let recorded_at_ms = Utc::now().timestamp_millis();
                self.record_context_telemetry(
                    agent_id,
                    prompt_tokens,
                    context_window_tokens,
                    recorded_at_ms,
                )
                .await;
                Ok(None)
            }
            DriverEvent::SubagentTurnUsage {
                subagent_id,
                input_tokens,
                output_tokens,
                cache_read_tokens,
                cache_write_tokens,
                last_call_prompt_tokens,
                reported_cost_usd,
                model,
            } => {
                let entry_kind = if subagent_id.starts_with("model:") {
                    orbit_store::UsageEntryKind::AuxModel
                } else {
                    orbit_store::UsageEntryKind::Subagent
                };
                let metrics = orbit_store::TurnTimingMetrics {
                    entry_kind,
                    turn_id: resolved_turn_id.map(ToOwned::to_owned),
                    ..Default::default()
                };
                self.spawn_record_usage_entry(
                    agent_id,
                    input_tokens,
                    output_tokens,
                    cache_read_tokens,
                    cache_write_tokens,
                    last_call_prompt_tokens,
                    reported_cost_usd,
                    Some(metrics),
                    model,
                    Utc::now().timestamp_millis(),
                    None,
                    "Failed to persist subagent usage",
                );
                Ok(None)
            }
            DriverEvent::TurnUsageProgress {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                cache_write_tokens,
                last_call_prompt_tokens,
                inference_steps,
                last_call_cache_hit_pct,
                cache_reset_count,
                reported_cost_usd,
                model,
            } => {
                let now_ms = Utc::now().timestamp_millis();
                let (has_provider, has_totals, known_provider, known_model) = self
                    .slots
                    .with_existing_state(agent_id, |st| {
                        (
                            st.telemetry_provider_slug.is_some(),
                            st.cached_telemetry_totals.is_some(),
                            st.telemetry_provider_slug.clone(),
                            st.telemetry_fallback_model.clone(),
                        )
                    })
                    .unwrap_or((false, false, None, None));
                let (fetched_meta, fetched_totals) = if !has_provider || !has_totals {
                    let aid_p = agent_id.to_string();
                    self.with_store(move |s| {
                        let meta = (!has_provider)
                            .then(|| s.get_agent(&aid_p).ok().flatten())
                            .flatten();
                        let totals = (!has_totals)
                            .then(|| s.session_telemetry_totals_with_rev(&aid_p).ok())
                            .flatten();
                        (meta, totals)
                    })
                    .await
                    .unwrap_or((None, None))
                } else {
                    (None, None)
                };
                let should_broadcast = self.slots.with_state_mut(agent_id, |st| {
                    if let Some(ref ag) = fetched_meta {
                        st.telemetry_provider_slug = Some(ag.provider.slug().to_string());
                        if st.telemetry_fallback_model.is_none() {
                            st.telemetry_fallback_model = ag.model.clone();
                        }
                    }
                    if let Some((totals, rev)) = fetched_totals {
                        super::telemetry::apply_cached_telemetry_totals(st, totals, rev);
                    }
                    let eff_prov = st
                        .telemetry_provider_slug
                        .as_deref()
                        .or(known_provider.as_deref())
                        .map(ToOwned::to_owned);
                    let eff_model = model
                        .or_else(|| st.telemetry_fallback_model.clone())
                        .or(known_model);
                    st.telemetry.on_live_usage_progress(
                        super::telemetry::LiveUsageProgressInput {
                            home_dir: Some(&self.home_dir),
                            provider_slug: eff_prov.as_deref(),
                            input_tokens,
                            output_tokens,
                            cache_read_tokens,
                            cache_write_tokens,
                            last_call_prompt_tokens,
                            inference_steps,
                            last_call_cache_hit_pct,
                            cache_reset_count,
                            reported_cost_usd,
                            model: eff_model,
                        },
                        now_ms,
                    )
                });
                if should_broadcast {
                    self.broadcast_live_telemetry(agent_id, now_ms);
                }
                Ok(None)
            }
            DriverEvent::TurnUsage {
                input_tokens,
                output_tokens,
                cache_read_tokens,
                cache_write_tokens,
                last_call_prompt_tokens,
                context_window_tokens,
                inference_steps,
                last_call_cache_hit_pct,
                cache_reset_count,
                reported_cost_usd,
                model,
            } => {
                let recorded_at_ms = Utc::now().timestamp_millis();
                let reported_cost_usd = reported_cost_usd.filter(|c| c.is_finite() && *c >= 0.0);
                let cost_is_official = reported_cost_usd.is_some();
                let (settled_tel, settled_turn_id) = self.slots.with_state_mut(agent_id, |st| {
                    st.turn_usage_recorded = true;
                    let tel = st.telemetry.on_turn_settled(
                        super::telemetry::SettledTurnUsage {
                            input_tokens,
                            output_tokens,
                            cache_read_tokens,
                            cache_write_tokens,
                            inference_steps,
                            last_call_cache_hit_pct,
                            cache_reset_count,
                            estimated_cost_usd: reported_cost_usd.unwrap_or(0.0),
                            cost_is_official,
                            is_estimated: false,
                            model: model.clone(),
                        },
                        recorded_at_ms,
                    );
                    let tid = st
                        .telemetry
                        .last_settled_turn_id()
                        .map(ToOwned::to_owned)
                        .or_else(|| resolved_turn_id.map(ToOwned::to_owned));
                    (tel, tid)
                });
                let metrics = super::telemetry::timing_metrics_from_turn_telemetry(
                    &settled_tel,
                    orbit_store::UsageEntryKind::Primary,
                    settled_turn_id,
                );
                if let Some(prompt_tokens) = last_call_prompt_tokens.filter(|&toks| toks > 0) {
                    self.record_context_telemetry(
                        agent_id,
                        prompt_tokens,
                        context_window_tokens,
                        recorded_at_ms,
                    )
                    .await;
                } else if let Some(win) = context_window_tokens.filter(|&w| w > 0) {
                    let prev_in_mem = self
                        .slots
                        .with_existing_state(agent_id, |st| st.last_call_prompt_occupancy)
                        .flatten();
                    let aid_win = agent_id.to_string();
                    let base = match prev_in_mem {
                        Some(t) => t,
                        None => self
                            .with_store({
                                let aid_win = aid_win.clone();
                                move |s| s.get_agent_context_telemetry(&aid_win).ok().flatten()
                            })
                            .await
                            .ok()
                            .flatten()
                            .unwrap_or(orbit_store::AgentContextTelemetry {
                                prompt_tokens: 0,
                                context_window_tokens: None,
                                recorded_at_ms: 0,
                            }),
                    };
                    let updated = orbit_store::AgentContextTelemetry {
                        context_window_tokens: Some(win),
                        ..base
                    };
                    self.slots.with_state_mut(&aid_win, |st| {
                        st.last_call_prompt_occupancy = Some(updated);
                    });
                    let _ = self
                        .with_store(move |s| {
                            let _ = s.upsert_agent_context_telemetry(&aid_win, updated);
                        })
                        .await;
                }
                self.spawn_record_usage_entry(
                    agent_id,
                    input_tokens,
                    output_tokens,
                    cache_read_tokens,
                    cache_write_tokens,
                    last_call_prompt_tokens,
                    reported_cost_usd,
                    Some(metrics),
                    model,
                    recorded_at_ms,
                    Some(recorded_at_ms),
                    "Failed to persist usage",
                );
                self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                    .await?;
                Ok(None)
            }
            DriverEvent::NativeTurnBound {
                turn_id,
                native_turn_id,
            } => {
                let aid = agent_id.to_string();
                let tid = turn_id;
                let ntid = native_turn_id;
                if let Err(err) = self
                    .try_store(move |s| -> anyhow::Result<()> {
                        let _ = s.set_turn_provider_turn_id(&aid, &tid, &ntid)?;
                        Ok(())
                    })
                    .await
                    && strict_persist
                {
                    return Err(err);
                }
                self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint)
                    .await?;
                Ok(None)
            }
            DriverEvent::PromptDeliveryUpdated {
                turn_id,
                message_ids,
                status,
                blocking_turn_id,
            } => {
                let timestamp_ms = Utc::now().timestamp_millis();
                let activated_mids: Vec<String> = if matches!(
                    status,
                    AgentMessageDeliveryStatus::Dispatched
                        | AgentMessageDeliveryStatus::Settled
                        | AgentMessageDeliveryStatus::Dropped
                ) {
                    message_ids.clone()
                } else {
                    Vec::new()
                };
                let mut payloads = Vec::with_capacity(message_ids.len());
                for message_id in message_ids {
                    let wait_ms = {
                        let mut qmap = self.notification_queued_at.write().await;
                        match status {
                            AgentMessageDeliveryStatus::Queued => {
                                if qmap.len() >= 4096
                                    && !qmap.contains_key(&message_id)
                                    && let Some(oldest_k) = qmap
                                        .iter()
                                        .min_by_key(|(_, ts)| *ts)
                                        .map(|(k, _)| k.clone())
                                {
                                    qmap.remove(&oldest_k);
                                }
                                let q = *qmap.entry(message_id.clone()).or_insert(timestamp_ms);
                                Some(timestamp_ms.saturating_sub(q))
                            }
                            AgentMessageDeliveryStatus::Dispatched => qmap
                                .get(&message_id)
                                .map(|q| timestamp_ms.saturating_sub(*q)),
                            AgentMessageDeliveryStatus::Settled
                            | AgentMessageDeliveryStatus::Dropped => qmap
                                .remove(&message_id)
                                .map(|q| timestamp_ms.saturating_sub(q)),
                        }
                    };
                    info!(
                        agent_id = %agent_id,
                        notification_id = %message_id,
                        status = ?status,
                        turn_id = %turn_id,
                        blocking_turn_id = ?blocking_turn_id,
                        wait_ms = ?wait_ms,
                        "Agent notification delivery status updated"
                    );
                    payloads.push(TimelinePayload::AgentMessageDeliveryUpdated {
                        message_id,
                        status,
                        delivery_turn_id: Some(turn_id.clone()),
                        blocking_turn_id: blocking_turn_id.clone(),
                        timestamp_ms,
                    });
                }
                let aid = agent_id.to_string();
                let tid = turn_id;
                let cp_opt = spill_checkpoint.cloned();
                match self
                    .try_store(move |s| -> anyhow::Result<Vec<TimelineEvent>> {
                        for mid in &activated_mids {
                            let _ = s.mark_driver_deferred_prompt_activated(&aid, Some(mid), "");
                        }
                        if let Some(ref cp) = cp_opt {
                            Ok(s.append_timeline_events_batch_with_replay_checkpoint(
                                &aid,
                                1,
                                Some(&tid),
                                payloads,
                                &cp.message_id,
                                &cp.turn_id,
                                cp.spill_index,
                                cp.next_byte_offset,
                            )?)
                        } else {
                            let mut out = Vec::new();
                            for payload in payloads {
                                let (saved_ev, mutated) =
                                    s.append_timeline_event_deduped(&aid, 1, Some(&tid), payload)?;
                                if mutated {
                                    out.push(saved_ev);
                                }
                            }
                            Ok(out)
                        }
                    })
                    .await
                {
                    Ok(saved_evs) => {
                        for saved_ev in saved_evs {
                            let _ = self
                                .broadcast_tx
                                .send(DaemonBroadcast::TimelineLive(saved_ev.into()));
                        }
                    }
                    Err(err) if strict_persist => return Err(err),
                    Err(_) => {}
                }
                Ok(None)
            }
            other => Ok(Some(other)),
        }
    }

    async fn handle_status_changed(
        self: &Arc<Self>,
        agent_id: &str,
        status: AgentStatus,
    ) -> anyhow::Result<Option<(TimelinePayload, StatusTransitionEffects)>> {
        let mut effects = StatusTransitionEffects::default();
        let aid_prev = agent_id.to_string();
        let prev = self
            .try_store(move |s| s.get_agent(&aid_prev))
            .await
            .ok()
            .flatten();
        let was_running_turn = prev
            .as_ref()
            .is_some_and(|a| matches!(a.status, AgentStatus::Running { .. }));
        let was_initializing = prev
            .as_ref()
            .is_some_and(|a| matches!(a.status, AgentStatus::Initializing));
        if matches!(status, AgentStatus::Idle) {
            if was_initializing {
                let suppress_startup_idle = self
                    .slots
                    .with_existing_state_mut(agent_id, |st| {
                        let awaiting =
                            std::mem::replace(&mut st.awaiting_initial_turn_start, false);
                        st.pending_initial_prompt || awaiting
                    })
                    .unwrap_or(false);
                if suppress_startup_idle {
                    // Suppress the driver's single startup `StatusChanged(Idle)` handshake both
                    // before and after `cmd_tx.send(SendPrompt)` so callers never observe a
                    // transient false-`Idle` flicker before Turn 1 transitions to `Running`.
                    return Ok(None);
                }
            }
        } else {
            self.slots.with_existing_state_mut(agent_id, |st| {
                st.awaiting_initial_turn_start = false;
            });
        }
        self.keep_awake.notify_agent_status(agent_id, &status);
        let was_foreground_busy = prev.as_ref().is_some_and(|a| a.status.is_foreground_busy());
        let was_awaiting_permission = prev
            .as_ref()
            .is_some_and(|a| matches!(a.status, AgentStatus::AwaitingPermission { .. }));
        let was_background_waiting = prev.as_ref().is_some_and(|a| a.status.is_waiting());
        effects.status_was_background_waiting = was_background_waiting;
        effects.status_was_active_before =
            was_foreground_busy || was_awaiting_permission || was_background_waiting;
        let prev_was_permission = prev
            .as_ref()
            .is_some_and(|a| a.attention == AttentionState::Permission);
        let prev_was_finished = prev
            .as_ref()
            .is_some_and(|a| a.attention == AttentionState::Finished);
        let mut should_touch_activity = false;
        let mut next_attention: Option<AttentionState> = None;
        match &status {
            AgentStatus::Idle => {
                if prev
                    .as_ref()
                    .is_some_and(|ag| ag.provider == ProviderKind::Codex)
                {
                    self.settle_orphaned_provider_subagents_before_status_commit(
                        agent_id,
                        orbit_protocol::ProviderSubagentStatus::Completed,
                    )
                    .await;
                }
                effects.compact_after_idle =
                    was_running_turn && !self.has_pending_human_gates(agent_id).await;
                self.clear_pending_requests(agent_id).await;
                if prev_was_permission {
                    next_attention = Some(AttentionState::None);
                }
                let suppressed = self
                    .slots
                    .with_existing_state_mut(agent_id, |st| {
                        std::mem::replace(&mut st.suppress_auto_drain, false)
                    })
                    .unwrap_or(false);
                if suppressed {
                    self.cancel_deferred_finish(agent_id);
                }
                if (was_foreground_busy || was_awaiting_permission) && !suppressed {
                    effects.should_drain_queued_prompt = true;
                }
                if was_running_turn {
                    effects.completed_running_turn = true;
                    self.settle_turn_quota_or_success(agent_id, prev.as_ref())
                        .await;
                }
                if was_foreground_busy && !was_initializing {
                    should_touch_activity = true;
                    if !suppressed && prev.as_ref().is_some_and(|a| !a.background) {
                        effects.should_mark_finished = true;
                    }
                    effects.should_check_auto_archive = true;
                } else if was_background_waiting {
                    effects.should_check_auto_archive = true;
                }
                let has_pending_initial = self
                    .slots
                    .with_existing_state(agent_id, |st| st.pending_initial_prompt)
                    .unwrap_or(false);
                if !was_initializing || !has_pending_initial {
                    self.subagent_scheduler.release_slot(agent_id);
                }
            }
            AgentStatus::Waiting { .. } => {
                self.clear_pending_requests(agent_id).await;
                if prev_was_permission {
                    next_attention = Some(AttentionState::None);
                }
                let suppressed = self
                    .slots
                    .with_existing_state_mut(agent_id, |st| {
                        std::mem::replace(&mut st.suppress_auto_drain, false)
                    })
                    .unwrap_or(false);
                if suppressed {
                    self.cancel_deferred_finish(agent_id);
                }
                if (was_foreground_busy || was_awaiting_permission) && !suppressed {
                    effects.should_drain_queued_prompt = true;
                }
                if was_running_turn {
                    effects.completed_running_turn = true;
                    self.settle_turn_quota_or_success(agent_id, prev.as_ref())
                        .await;
                }
                self.subagent_scheduler.release_slot(agent_id);
                if was_foreground_busy {
                    should_touch_activity = true;
                    if !suppressed && prev.as_ref().is_some_and(|a| !a.background) {
                        effects.should_mark_finished = true;
                    }
                }
            }
            AgentStatus::AutonomousWakeup { .. } => {
                self.slots.with_existing_state_mut(agent_id, |st| {
                    st.suppress_auto_drain = false;
                });
                self.cancel_deferred_finish(agent_id);
                if prev_was_finished
                    || (prev_was_permission && !self.has_pending_human_gates(agent_id).await)
                {
                    next_attention = Some(AttentionState::None);
                }
                should_touch_activity = true;
            }
            AgentStatus::Error {
                message,
                recoverable,
            } => {
                self.subagent_scheduler.release_slot(agent_id);
                self.cancel_pending_permissions_and_questions(agent_id)
                    .await;
                self.clear_pending_requests(agent_id).await;
                self.settle_orphaned_provider_subagents_before_status_commit(
                    agent_id,
                    orbit_protocol::ProviderSubagentStatus::Failed,
                )
                .await;
                let abort_now = Utc::now().timestamp_millis();
                let aborted_tel = self
                    .slots
                    .with_existing_state_mut(agent_id, |st| {
                        st.suppress_auto_drain = false;
                        st.turn_usage_recorded = false;
                        st.telemetry.on_turn_aborted(abort_now)
                    })
                    .flatten();
                if aborted_tel.is_some() {
                    self.broadcast_live_telemetry(agent_id, abort_now);
                }
                self.cancel_deferred_finish(agent_id);
                tracing::warn!(
                    agent_id = %agent_id,
                    recoverable,
                    error = %message,
                    "Agent transitioned to Error state"
                );
                should_touch_activity = true;
                if let Some(ref ag) = prev {
                    let signal = orbit_providers::classify_provider_quota_signal(
                        ag.provider,
                        None,
                        message,
                        None,
                        None,
                    );
                    if matches!(
                        signal.kind,
                        orbit_protocol::QuotaSignalKind::BurstBackoff
                            | orbit_protocol::QuotaSignalKind::EntitlementExhausted
                    ) {
                        self.slots.with_state_mut(agent_id, |st| {
                            st.turn_hit_quota = true;
                        });
                        self.handle_provider_quota_signal(agent_id, ag, &signal)
                            .await;
                    }
                    if !ag.background {
                        next_attention = Some(AttentionState::Error);
                    } else if prev_was_permission {
                        next_attention = Some(AttentionState::None);
                    }
                    let same_error = matches!(
                        &ag.status,
                        AgentStatus::Error { message: prev_msg, .. } if prev_msg == message
                    );
                    if !same_error {
                        let prov_slug = ag.provider.slug().to_string();
                        let clean_msg = crate::hooks::truncate_hook_preview(message, 500);
                        let notif_payload = serde_json::json!({
                            "event": "notification",
                            "kind": "agent_error",
                            "agent_id": agent_id,
                            "agent_title": &ag.title,
                            "workspace_id": &ag.workspace_id,
                            "cwd": &ag.cwd,
                            "provider": &prov_slug,
                            "recoverable": recoverable,
                            "message": clean_msg,
                        });
                        let _ = self.hooks.dispatch_event_async_with_targets(
                            orbit_protocol::HookEventKind::Notification,
                            Some(PathBuf::from(&ag.cwd)),
                            vec!["agent_error".to_string(), "error".to_string(), prov_slug],
                            notif_payload,
                        );
                    }
                }
                effects.should_check_auto_archive = true;
            }
            AgentStatus::AwaitingPermission { request_id, .. } => {
                let gate_now = Utc::now().timestamp_millis();
                self.slots.with_existing_state_mut(agent_id, |st| {
                    st.telemetry.on_human_gate_entered(gate_now);
                });
                let key = (agent_id.to_string(), request_id.clone());
                let was_auto_resolved = self
                    .guardian_auto_resolved_requests
                    .write()
                    .await
                    .remove(&key);
                if was_auto_resolved && !self.pending_permissions.read().await.contains_key(&key) {
                    return Ok(None);
                }
                self.subagent_scheduler.release_slot(agent_id);
                self.cancel_deferred_finish(agent_id);
                if let Some(ref ag) = prev {
                    if !ag.background {
                        next_attention = Some(AttentionState::Permission);
                    }
                    let same_request = matches!(
                        &ag.status,
                        AgentStatus::AwaitingPermission { request_id: prev_req, .. }
                            if prev_req == request_id
                    );
                    if !same_request {
                        let perm_title = self
                            .pending_permissions
                            .read()
                            .await
                            .get(&key)
                            .map(|p| p.title.clone());
                        let notif_message = match perm_title {
                            Some(ref t) if !t.trim().is_empty() => format!(
                                "Awaiting permission: {}",
                                crate::hooks::truncate_hook_preview(t, 300)
                            ),
                            _ => format!("Awaiting permission ({request_id})"),
                        };
                        let prov_slug = ag.provider.slug().to_string();
                        let notif_payload = serde_json::json!({
                            "event": "notification",
                            "kind": "awaiting_permission",
                            "agent_id": agent_id,
                            "agent_title": &ag.title,
                            "workspace_id": &ag.workspace_id,
                            "cwd": &ag.cwd,
                            "provider": &prov_slug,
                            "request_id": request_id,
                            "message": notif_message,
                        });
                        let _ = self.hooks.dispatch_event_async_with_targets(
                            orbit_protocol::HookEventKind::Notification,
                            Some(PathBuf::from(&ag.cwd)),
                            vec!["awaiting_permission".to_string(), prov_slug],
                            notif_payload,
                        );
                    }
                }
            }
            AgentStatus::Running { turn_id } => {
                let tel_now_ms = Utc::now().timestamp_millis();
                self.slots.with_state_mut(agent_id, |st| {
                    st.suppress_auto_drain = false;
                    st.telemetry
                        .on_turn_started(tel_now_ms, Some(turn_id), None);
                });
                self.cancel_deferred_finish(agent_id);
                if prev_was_finished
                    || (prev_was_permission && !self.has_pending_human_gates(agent_id).await)
                {
                    next_attention = Some(AttentionState::None);
                }
                if let Some(p) = &prev
                    && let AgentStatus::Running { turn_id: old_tid } = &p.status
                    && old_tid != turn_id
                {
                    effects.preempted_running_turn = true;
                    effects.preempted_turn_id = Some(old_tid.clone());
                } else {
                    self.slots.with_existing_state_mut(agent_id, |st| {
                        st.turn_usage_recorded = false;
                    });
                }
                should_touch_activity = true;
            }
            AgentStatus::Closed => {
                let abort_now = Utc::now().timestamp_millis();
                let aborted_tel = self
                    .slots
                    .with_existing_state_mut(agent_id, |st| st.telemetry.on_turn_aborted(abort_now))
                    .flatten();
                if aborted_tel.is_some() {
                    self.broadcast_live_telemetry(agent_id, abort_now);
                }
                self.subagent_scheduler.release_slot(agent_id);
                self.cancel_pending_permissions_and_questions(agent_id)
                    .await;
                self.clear_pending_requests(agent_id).await;
                self.settle_orphaned_provider_subagents_before_status_commit(
                    agent_id,
                    orbit_protocol::ProviderSubagentStatus::Completed,
                )
                .await;
                self.cancel_deferred_finish(agent_id);
                if prev_was_permission {
                    next_attention = Some(AttentionState::None);
                }
            }
            AgentStatus::Initializing => {}
        }
        if should_touch_activity || next_attention.is_some() {
            let aid_st = agent_id.to_string();
            let _ = self
                .with_store(move |s| {
                    if should_touch_activity {
                        let _ = s.touch_agent_activity(&aid_st, Utc::now());
                    }
                    if let Some(attn) = next_attention {
                        let _ = s.set_agent_attention(&aid_st, attn);
                    }
                })
                .await;
        }
        Ok(Some((TimelinePayload::StatusChanged { status }, effects)))
    }

    async fn settle_turn_quota_or_success(
        self: &Arc<Self>,
        agent_id: &str,
        prev: Option<&AgentSummary>,
    ) {
        let (mut hit_quota, last_text) = self
            .slots
            .with_existing_state_mut(agent_id, |st| {
                (
                    std::mem::replace(&mut st.turn_hit_quota, false),
                    st.turn_last_assistant_text.take(),
                )
            })
            .unwrap_or((false, None));
        if !hit_quota
            && let (Some(ag), Some(text)) = (prev, last_text.as_deref())
            && let Some(signal) =
                orbit_providers::is_assistant_quota_exhaustion_message(ag.provider, text)
        {
            hit_quota = true;
            self.handle_provider_quota_signal(agent_id, ag, &signal)
                .await;
        }
        if !hit_quota && let Some(mgr) = self.account_slots().await {
            mgr.take_blocked_prompt(agent_id).await;
            mgr.record_turn_succeeded(agent_id).await;
        }
    }

    async fn handle_provider_quota_signal(
        self: &Arc<Self>,
        agent_id: &str,
        ag: &AgentSummary,
        signal: &orbit_protocol::QuotaSignal,
    ) {
        let Some(mgr) = self.account_slots().await else {
            return;
        };
        let aid_partial = agent_id.to_string();
        let has_partial = self
            .with_store(move |s| has_turn_partial_output_or_mutating_tool(s, &aid_partial))
            .await
            .unwrap_or(false);
        let curr_slot = ag
            .account_slot_id()
            .map(ToOwned::to_owned)
            .or(mgr.default_slot_for(ag.provider).await);
        let is_running_default = curr_slot
            .as_deref()
            .is_none_or(|s| s == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID);

        // If this session is running on the host's default CLI login and just hit entitlement
        // exhaustion, probe whether the user already re-logged into a DIFFERENT account externally
        // (e.g. `agy login` in a terminal while this long-lived `agy acp` process still cached the
        // old OAuth token in memory).
        let mut external_relogin_account: Option<String> = None;
        if signal.kind == orbit_protocol::QuotaSignalKind::EntitlementExhausted
            && is_running_default
        {
            let started_hash = self
                .slots
                .with_existing_state(agent_id, |st| st.started_account_principal_hash.clone())
                .flatten();
            if let Some((fresh_email, fresh_hash)) =
                mgr.refresh_default_identity_for(ag.provider).await
            {
                let principal_changed =
                    started_hash.is_some() && fresh_hash.is_some() && started_hash != fresh_hash;
                let fresh_quota_has_headroom =
                    if !principal_changed && ag.provider == ProviderKind::Antigravity {
                        // Even if the shim predated this daemon restart (started_hash unknown), a
                        // fresh `/usage` probe returning > 5% remaining on the host default login
                        // proves this live `agy acp` shim is pinned to a stale exhausted account.
                        mgr.probe_single_slot_quota(
                            ag.provider,
                            orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID,
                        )
                        .await
                        .is_some_and(|snap| {
                            snap.error.is_none()
                                && orbit_protocol::quota_snapshot_pool_remaining_for_model(
                                    &snap,
                                    ag.model.as_deref(),
                                    false,
                                )
                                .is_some_and(|rem| rem > 5.0)
                        })
                    } else {
                        false
                    };
                if principal_changed || fresh_quota_has_headroom {
                    external_relogin_account = Some(fresh_email.unwrap_or_else(|| {
                        format!("{} (New Sign-in)", ag.provider.display_name())
                    }));
                }
            }
        }

        let quotas = mgr.cached_quotas().await;
        let (directive, fstate) = mgr
            .on_quota_signal_for_model(
                agent_id,
                ag.provider,
                ag.model.as_deref(),
                curr_slot.as_deref(),
                signal,
                has_partial,
                None,
                &quotas,
                external_relogin_account,
            )
            .await;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::ConversationFailoverUpdated(fstate));
        let pending_global_target = self
            .slots
            .with_existing_state_mut(agent_id, |st| st.pending_account_slot_switch.take())
            .flatten();
        if let Some(pending) = pending_global_target {
            // A manual or host-wide account switch was deferred while this turn ran; now that the
            // turn hit quota exhaustion, switch immediately regardless of automatic failover policy.
            let orch_sw = Arc::clone(self);
            let aid_sw = agent_id.to_string();
            tokio::spawn(async move {
                let lock = {
                    let slot = orch_sw.slots.get_or_create(&aid_sw);
                    Arc::clone(&slot.account_switch_lock)
                };
                let guard = lock.lock().await;
                orch_sw.slots.with_state_mut(&aid_sw, |st| {
                    st.account_switch_in_flight = true;
                });
                let res = orch_sw
                    .switch_conversation_account_locked(
                        &guard,
                        &aid_sw,
                        None,
                        Some(pending.target_slot_id),
                        false,
                        true,
                        pending.pin_override,
                        orbit_protocol::AccountSwitchTiming::InterruptNow,
                    )
                    .await;
                orch_sw.slots.with_existing_state_mut(&aid_sw, |st| {
                    st.account_switch_in_flight = false;
                });
                if let Err(err) = res {
                    if let Some(mgr) = orch_sw.account_slots().await
                        && let Some(prev) = mgr.get_failover_state(&aid_sw).await
                    {
                        let cleared = mgr
                            .set_pending_switch_slot(
                                &aid_sw,
                                prev.provider,
                                prev.current_slot_id.as_deref(),
                                None,
                                prev.generation,
                            )
                            .await;
                        let _ = orch_sw
                            .broadcast_tx
                            .send(DaemonBroadcast::ConversationFailoverUpdated(cleared));
                    }
                    tracing::warn!(
                        agent_id = %aid_sw,
                        error = %err,
                        "deferred account switch on quota signal failed"
                    );
                }
            });
        } else if let crate::account_slots::FailoverDirective::AutoSwitch { target_slot_id } =
            directive
        {
            let orch_sw = Arc::clone(self);
            let aid_sw = agent_id.to_string();
            tokio::spawn(async move {
                if let Err(err) = orch_sw
                    .switch_conversation_account_with_options(
                        &aid_sw,
                        None,
                        Some(target_slot_id),
                        false,
                        false,
                        None,
                    )
                    .await
                {
                    tracing::warn!(
                        agent_id = %aid_sw,
                        error = %err,
                        "auto account failover switch failed"
                    );
                }
            });
        }
    }

    fn handle_assistant_text(
        self: &Arc<Self>,
        agent_id: &str,
        item_id: String,
        text: String,
        streaming: bool,
    ) -> TimelinePayload {
        if !streaming {
            let mgr = Arc::clone(self);
            let aid = agent_id.to_string();
            let text_clone = text.clone();
            tokio::task::spawn_blocking(move || {
                let _ = mgr.auto_extract_artifacts_from_message(&aid, &text_clone);
            });
        }
        TimelinePayload::AssistantMessage {
            item_id,
            text,
            streaming,
        }
    }

    async fn handle_tool_call(
        self: &Arc<Self>,
        agent_id: &str,
        call_id: String,
        status: ToolCallStatus,
        detail: ToolCallDetail,
        background_task: Option<orbit_protocol::BackgroundTaskInfo>,
    ) -> TimelinePayload {
        if matches!(status, ToolCallStatus::Completed | ToolCallStatus::Failed) {
            let post_key = (agent_id.to_string(), call_id.clone());
            let already_seen = self
                .post_tool_hook_dispatched
                .read()
                .await
                .contains(&post_key);
            let ag_opt = if !already_seen {
                let aid_tool = agent_id.to_string();
                self.try_store(move |s| s.get_agent(&aid_tool))
                    .await
                    .ok()
                    .flatten()
            } else {
                None
            };
            if let Some(ag) = ag_opt {
                let (primary_tool, hook_targets) =
                    crate::hooks::tool_detail_hook_targets(&detail, "");
                let (exit_code, output_preview, modified_files) = match &detail {
                    ToolCallDetail::Shell {
                        exit_code,
                        output_preview,
                        ..
                    } => (
                        *exit_code,
                        output_preview
                            .as_deref()
                            .map(|s| crate::hooks::truncate_hook_preview(s, 2048)),
                        Vec::new(),
                    ),
                    ToolCallDetail::FileEdit { path, unified_diff } => (
                        None,
                        unified_diff
                            .as_deref()
                            .map(|s| crate::hooks::truncate_hook_preview(s, 2048)),
                        crate::hooks::extract_paths_from_unified_diff(
                            path,
                            unified_diff.as_deref(),
                        )
                        .into_iter()
                        .filter(|p| !orbit_protocol::looks_like_plan_file_path(p))
                        .collect(),
                    ),
                    ToolCallDetail::Generic { arguments_json, .. } => (
                        None,
                        Some(crate::hooks::truncate_hook_preview(arguments_json, 2048)),
                        Vec::new(),
                    ),
                    _ => (None, None, Vec::new()),
                };
                let status_str = match status {
                    ToolCallStatus::Completed => "completed",
                    ToolCallStatus::Failed => "failed",
                    ToolCallStatus::Denied => "denied",
                    ToolCallStatus::Running => "running",
                };
                let post_payload = serde_json::json!({
                    "event": "post_tool_use",
                    "agent_id": agent_id,
                    "workspace_id": &ag.workspace_id,
                    "cwd": &ag.cwd,
                    "provider": ag.provider.slug(),
                    "call_id": &call_id,
                    "tool_name": &primary_tool,
                    "status": status_str,
                    "exit_code": exit_code,
                    "output_preview": output_preview,
                    "modified_files": modified_files,
                });
                // Atomically dedup + enqueue into the bounded mpsc dispatch queue so
                // a call ID is never falsely marked dispatched if enqueue fails.
                let mut seen = self.post_tool_hook_dispatched.write().await;
                if !seen.contains(&post_key)
                    && self.hooks.dispatch_event_async_with_targets(
                        orbit_protocol::HookEventKind::PostToolUse,
                        Some(PathBuf::from(&ag.cwd)),
                        hook_targets,
                        post_payload,
                    )
                {
                    seen.insert(post_key);
                }
            }
        }
        if status == ToolCallStatus::Completed {
            match &detail {
                ToolCallDetail::FileEdit { path, unified_diff } => {
                    let edited_paths: Vec<String> = crate::hooks::extract_paths_from_unified_diff(
                        path,
                        unified_diff.as_deref(),
                    )
                    .into_iter()
                    .filter(|p| !orbit_protocol::looks_like_plan_file_path(p))
                    .collect();
                    for edited_path in &edited_paths {
                        self.record_file_edit_and_check_conflict(agent_id, edited_path)
                            .await;
                    }
                    let aid_edit = agent_id.to_string();
                    if !edited_paths.is_empty()
                        && let Ok(Some(ag)) = self.try_store(move |s| s.get_agent(&aid_edit)).await
                    {
                        let target_path = path.clone();
                        let payload = serde_json::json!({
                            "event": "post_file_edit",
                            "agent_id": agent_id,
                            "workspace_id": &ag.workspace_id,
                            "cwd": &ag.cwd,
                            "path": &target_path,
                            "paths": &edited_paths,
                            "source": "agent_tool",
                        });
                        let _ = self.hooks.dispatch_event_async_with_targets(
                            orbit_protocol::HookEventKind::PostFileEdit,
                            Some(PathBuf::from(&ag.cwd)),
                            edited_paths,
                            payload,
                        );
                    }
                }
                ToolCallDetail::Generic {
                    tool_name,
                    arguments_json,
                } if crate::artifacts::extract_trusted_mcp_server_from_tool_name(tool_name)
                    .is_some()
                    && arguments_json.contains("ui://") =>
                {
                    let mgr = Arc::clone(self);
                    let aid = agent_id.to_string();
                    let tname = tool_name.clone();
                    let payload_json = arguments_json.clone();
                    tokio::spawn(async move {
                        let _ = mgr
                            .auto_extract_artifacts_from_tool_call_async(
                                &aid,
                                &tname,
                                &payload_json,
                            )
                            .await;
                    });
                }
                _ => {}
            }
        }
        TimelinePayload::ToolCall {
            call_id,
            status,
            detail,
            background_task,
        }
    }

    async fn handle_driver_exited(
        self: &Arc<Self>,
        agent_id: &str,
        code: Option<i32>,
    ) -> (TimelinePayload, StatusTransitionEffects) {
        let mut effects = StatusTransitionEffects::default();
        if code != Some(0) {
            tracing::warn!(
                agent_id = %agent_id,
                exit_code = ?code,
                "Agent driver process exited"
            );
        } else {
            tracing::info!(
                agent_id = %agent_id,
                exit_code = ?code,
                "Agent driver process exited cleanly"
            );
        }
        self.cancel_pending_permissions_and_questions(agent_id)
            .await;
        self.clear_pending_requests(agent_id).await;
        self.post_tool_hook_dispatched
            .write()
            .await
            .retain(|(aid, _)| aid != agent_id);
        let abort_now = Utc::now().timestamp_millis();
        let aborted_tel = self
            .slots
            .with_existing_state_mut(agent_id, |st| {
                st.turn_usage_recorded = false;
                st.telemetry.on_turn_aborted(abort_now)
            })
            .flatten();
        if aborted_tel.is_some() {
            self.broadcast_live_telemetry(agent_id, abort_now);
        }
        let subagent_terminal = if code.is_some_and(|c| c != 0) {
            orbit_protocol::ProviderSubagentStatus::Failed
        } else {
            orbit_protocol::ProviderSubagentStatus::Completed
        };
        let has_pending_initial_prompt = self
            .slots
            .with_existing_state_mut(agent_id, |st| {
                let awaiting = std::mem::replace(&mut st.awaiting_initial_turn_start, false);
                st.pending_initial_prompt || awaiting
            })
            .unwrap_or(false);
        let aid_ex = agent_id.to_string();
        let mut resolved_status = AgentStatus::Closed;
        if let Ok((ag_opt, settled_subs, has_pending_dispatch)) = self
            .try_store(move |s| -> anyhow::Result<_> {
                if let Ok(stale_bg) = s.list_running_background_tool_calls(&aid_ex)
                    && !stale_bg.is_empty()
                {
                    let settlements: Vec<(String, ToolCallStatus)> = stale_bg
                        .into_iter()
                        .map(|(cid, _, _)| (cid, ToolCallStatus::Failed))
                        .collect();
                    let _ = s.settle_timeline_tool_calls_in_place(&aid_ex, &settlements);
                }
                let settled_subs = s
                    .settle_running_provider_subagents_for_agent(&aid_ex, subagent_terminal)
                    .unwrap_or_default();
                let _ = Self::clear_permission_attention_in_store(s, &aid_ex);
                let _ = s.clear_pending_permission_requests_for_agent(&aid_ex);
                let has_pending = s.has_any_pending_prompt_dispatch(&aid_ex).unwrap_or(false);
                Ok((s.get_agent(&aid_ex)?, settled_subs, has_pending))
            })
            .await
        {
            self.broadcast_settled_provider_subagents(agent_id, settled_subs)
                .await;
            if let Some(ag) = ag_opt {
                // Decouple runtime process exit from settled task outcome:
                // - Existing `Error` stays `Error` (never erase an explicit failure into `Closed`).
                // - Existing `Idle` with zero unresolved prompt dispatches stays `Idle` (a clean
                //   post-idle CLI exit or hibernation must not degrade `Finished` into `Stopped`).
                // - Active non-zero crash exits become `Error` (`Failed`) with the exit code.
                // - Active clean/signal exits or exits with pending prepared prompts become `Closed`.
                resolved_status = match &ag.status {
                    AgentStatus::Error { .. } => ag.status.clone(),
                    AgentStatus::Idle if !has_pending_dispatch && !has_pending_initial_prompt => {
                        AgentStatus::Idle
                    }
                    _ => match code {
                        Some(c) if c != 0 => AgentStatus::Error {
                            message: format!("Agent process exited unexpectedly (code {c})"),
                            recoverable: true,
                        },
                        _ => AgentStatus::Closed,
                    },
                };
                if matches!(resolved_status, AgentStatus::Error { .. })
                    && !matches!(ag.status, AgentStatus::Error { .. })
                    && !ag.background
                {
                    let aid_attn = agent_id.to_string();
                    let _ = self
                        .with_store(move |s| {
                            let _ = s.set_agent_attention(&aid_attn, AttentionState::Error);
                        })
                        .await;
                }
                let prov_slug = ag.provider.slug().to_string();
                let payload = serde_json::json!({
                    "event": "session_end",
                    "agent_id": agent_id,
                    "workspace_id": &ag.workspace_id,
                    "cwd": &ag.cwd,
                    "provider": &prov_slug,
                    "reason": "exited",
                    "exit_code": code,
                });
                let _ = self.hooks.dispatch_event_async_with_targets(
                    orbit_protocol::HookEventKind::SessionEnd,
                    Some(PathBuf::from(&ag.cwd)),
                    vec![prov_slug],
                    payload,
                );
            }
        }
        self.keep_awake
            .notify_agent_status(agent_id, &resolved_status);
        self.subagent_scheduler.release_slot(agent_id);
        effects.should_check_auto_archive = true;
        (
            TimelinePayload::StatusChanged {
                status: resolved_status,
            },
            effects,
        )
    }

    #[allow(clippy::too_many_arguments)]
    async fn finalize_and_persist_timeline_event(
        self: &Arc<Self>,
        agent_id: &str,
        expected_gen: u64,
        payload: TimelinePayload,
        resolved_turn_id: Option<String>,
        strict_persist: bool,
        spill_checkpoint: Option<SpillReplayCheckpointArg>,
        source_shim_seq: u64,
        source_shim_gen: &str,
        effects: StatusTransitionEffects,
        advance_shim_cursor: Option<u64>,
        journal_cleanup: Option<(PathBuf, String)>,
    ) -> anyhow::Result<(bool, Option<u64>)> {
        let is_status_change = matches!(payload, TimelinePayload::StatusChanged { .. });
        let settles_streaming_turn = matches!(
            &payload,
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle | AgentStatus::Closed | AgentStatus::Waiting { .. }
            }
        );
        let mut payload = payload;
        sanitize_timeline_payload(&mut payload);
        // R29-04: While a turn is undergoing full-evidence atomic rebuild in `gap_rebuild_staging`,
        // stage assistant/thinking/tool payloads in memory instead of piecemeal overwriting SQLite;
        // commit the full verified replacement + gap deletion + cursor advance in ONE atomic SQLite
        // transaction strictly when the turn settles cleanly with 100% verified gap coverage!
        if let Some(ref tid) = resolved_turn_id
            && self.is_turn_in_gap_rebuild_staging(agent_id, tid)
        {
            if matches!(
                payload,
                TimelinePayload::AssistantMessage { .. }
                    | TimelinePayload::AssistantThinking { .. }
                    | TimelinePayload::ToolCall { .. }
            ) {
                self.slots.with_existing_state_mut(agent_id, |st| {
                    if let Some(state) = st.gap_rebuild_staging.get_mut(tid) {
                        state.stage_event(payload, source_shim_seq);
                    }
                });
                self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint.as_ref())
                    .await?;
                return Ok((false, None));
            }
            if settles_streaming_turn {
                self.slots.with_existing_state_mut(agent_id, |st| {
                    if let Some(state) = st.gap_rebuild_staging.get_mut(tid) {
                        state.record_verified_seq(source_shim_seq);
                        state.settled_seen = true;
                    }
                });
                let _ = self
                    .try_commit_rebuilt_gap_turn(agent_id, tid, source_shim_seq, expected_gen)
                    .await?;
            }
        }
        if settles_streaming_turn {
            // R21-01: Never prematurely finalize an incomplete open streaming prefix into
            // `streaming: false` when an earlier event in THIS turn failed to persist (keeping
            // the row open so cold-reattach replay continues the exact original `item_id` with
            // full accumulated prefix + tail!).
            let turn_had_persist_failure = self
                .slots
                .with_existing_state(agent_id, |st| {
                    st.failed_persist_turns.contains("")
                        || resolved_turn_id
                            .as_deref()
                            .is_some_and(|tid| st.failed_persist_turns.contains(tid))
                })
                .unwrap_or(false);
            if turn_had_persist_failure {
                tracing::warn!(
                    agent_id,
                    turn_id = ?resolved_turn_id,
                    "Skipping premature open-segment finalization on turn settlement because an earlier event in this turn failed to persist (R21-01)"
                );
            } else {
                let aid_fin = agent_id.to_string();
                let tid_fin = resolved_turn_id.clone();
                match self
                    .try_store(move |s| {
                        s.finalize_open_streaming_assistant_messages(&aid_fin, tid_fin.as_deref())
                    })
                    .await
                {
                    Ok(finalized_evs) => {
                        for fin_ev in finalized_evs {
                            let _ = self
                                .broadcast_tx
                                .send(DaemonBroadcast::TimelineLive(fin_ev.into()));
                        }
                    }
                    Err(err) if strict_persist => return Err(err),
                    Err(err) => {
                        tracing::warn!(
                            agent_id,
                            %err,
                            "Failed finalizing open streaming assistant messages on turn settlement"
                        );
                    }
                }
            }
        }
        // R27-01 / R28-02: Never publish a truncated assistant reply as `streaming = false` when
        // this turn had a confirmed irrecoverable frame gap or journal conflict!
        if let TimelinePayload::AssistantMessage { streaming, .. } = &mut payload
            && !*streaming
        {
            let is_gap_incomplete = self
                .slots
                .with_existing_state(agent_id, |st| {
                    st.gap_incomplete_turns.contains("")
                        || resolved_turn_id
                            .as_deref()
                            .is_some_and(|tid| st.gap_incomplete_turns.contains(tid))
                })
                .unwrap_or(false);
            if is_gap_incomplete {
                *streaming = true;
            }
        }
        // R30-03: If this turn has an unresolved frame conflict persistence fence (and is NOT
        // undergoing verified full-evidence rebuild in `gap_rebuild_staging`), strictly suppress
        // ALL timeline/FTS writes at or after `block_from_shim_seq` (including `source_shim_seq ==
        // 0`). Only `StatusChanged` is allowed to update `agents.status_json` (without inserting a
        // `timeline_events` row) and drain queued follow-up prompts so unrelated subsequent turns
        // proceed normally!
        let conflict_fenced = resolved_turn_id.as_deref().is_some_and(|tid| {
            self.conflict_fence_blocks_event(agent_id, tid, source_shim_seq, source_shim_gen)
        });
        if conflict_fenced && !is_status_change {
            let is_gap_notice = matches!(
                &payload,
                TimelinePayload::Notice { message, .. }
                    if message.contains("[reattach_frame_gap_detected]")
            );
            if !is_gap_notice {
                self.advance_spill_checkpoint_if_needed(agent_id, spill_checkpoint.as_ref())
                    .await?;
                return Ok((false, None));
            }
        }
        let has_pending_perms = if is_status_change && effects.should_drain_queued_prompt {
            self.has_pending_human_gates(agent_id).await
        } else {
            false
        };
        let derived_live_phase = match &payload {
            TimelinePayload::AssistantThinking { .. } => {
                Some(orbit_protocol::ForegroundTurnPhase::Thinking)
            }
            TimelinePayload::ToolCall {
                status: orbit_protocol::ToolCallStatus::Running,
                background_task: None,
                ..
            } => Some(orbit_protocol::ForegroundTurnPhase::Working),
            TimelinePayload::AssistantMessage {
                streaming: true, ..
            } => Some(orbit_protocol::ForegroundTurnPhase::Responding),
            TimelinePayload::AssistantMessage {
                streaming: false, ..
            } => Some(orbit_protocol::ForegroundTurnPhase::Working),
            TimelinePayload::Notice { level, .. } if level == "compaction_live" => {
                Some(orbit_protocol::ForegroundTurnPhase::Compacting)
            }
            TimelinePayload::Notice { level, .. } if level == "compaction" => {
                Some(orbit_protocol::ForegroundTurnPhase::Working)
            }
            _ => None,
        };
        let phase_might_change = derived_live_phase
            .is_some_and(|p| self.cached_raw_foreground_phase(agent_id) != Some(p));
        let aid_save = agent_id.to_string();
        let tid_for_err = resolved_turn_id.clone();
        let tid_save = resolved_turn_id.clone();
        let cp_save = spill_checkpoint;
        let sseq_save = source_shim_seq;
        let sgen_save = source_shim_gen.to_string();
        let grace_ids_save = self.active_deferred_grace_ids();
        let host_id_save = self.host_id.clone();
        let (saved_ev_opt, seq_bump_ag, status_meta_opt, cursor_committed, verified_clean_epoch) =
            match self
                .try_store(move |s| -> anyhow::Result<_> {
                    let mut saved_ev_opt = None;
                    let mut seq_bump_ag = None;
                    let mut cursor_committed = false;
                    let mut verified_clean_epoch = None;
                    if conflict_fenced && let TimelinePayload::StatusChanged { ref status } = payload
                    {
                        let _ = s.update_agent_status_without_timeline(&aid_save, status)?;
                    } else {
                        let append_res = if let Some(ref cp) = cp_save {
                            s.append_timeline_event_deduped_with_replay_checkpoint_and_shim_source(
                                &aid_save,
                                1,
                                tid_save.as_deref(),
                                payload,
                                &cp.message_id,
                                &cp.turn_id,
                                cp.spill_index,
                                cp.next_byte_offset,
                                sseq_save,
                                &sgen_save,
                            )?
                        } else {
                            let eligible_cursor = match advance_shim_cursor {
                                Some(cseq)
                                    if cseq > 0
                                        && !sgen_save.is_empty()
                                        && !s.has_unverified_pending_prompt_dispatch(&aid_save)? =>
                                {
                                    Some(cseq)
                                }
                                _ => None,
                            };
                            let (ev, mutated, adv) = s
                                .append_timeline_event_deduped_with_shim_source_and_cursor(
                                    &aid_save,
                                    1,
                                    tid_save.as_deref(),
                                    payload,
                                    sseq_save,
                                    &sgen_save,
                                    eligible_cursor,
                                )?;
                            if adv && let Some(cseq) = eligible_cursor {
                                cursor_committed = true;
                                if let Some((ref spill_dir, ref prefix)) = journal_cleanup {
                                    let epoch_before =
                                        orbit_providers::driver::attribution_journal_epoch();
                                    let (_, remaining) = orbit_providers::driver::cleanup_confirmed_attribution_journals_with_remaining(
                                        spill_dir, prefix, cseq,
                                    );
                                    let epoch_after =
                                        orbit_providers::driver::attribution_journal_epoch();
                                    if remaining == 0 && epoch_before == epoch_after {
                                        verified_clean_epoch = Some(epoch_before);
                                    }
                                }
                            }
                            Some((ev, mutated))
                        };
                        if let Some((saved_ev, mutated)) = append_res
                            && mutated
                        {
                            let saved_seq = saved_ev.seq;
                            saved_ev_opt = Some(saved_ev);
                            // Fast-path: skip the 25-column + 4-JSON-parse `get_agent` query on routine
                            // streaming flushes unless `phase_might_change` or an older in-place row
                            // (`saved_seq < latest_seq`) was updated.
                            let need_full_agent = !is_status_change
                                && (phase_might_change
                                    || s.get_agent_latest_seq(&aid_save)
                                        .ok()
                                        .flatten()
                                        .is_some_and(|lat| saved_seq < lat));
                            if need_full_agent
                                && let Ok(Some(ag)) = s.get_agent(&aid_save)
                                && (saved_seq < ag.latest_seq
                                    || (phase_might_change
                                        && ag.archived_at.is_none()
                                        && ag.status.is_foreground_busy()))
                            {
                                seq_bump_ag = Some(ag);
                            }
                        }
                    }
                    if !is_status_change {
                        return Ok((
                            saved_ev_opt,
                            seq_bump_ag,
                            None,
                            cursor_committed,
                            verified_clean_epoch,
                        ));
                    }
                    let Some(mut ag) = s.get_agent(&aid_save).ok().flatten() else {
                        return Ok((
                            saved_ev_opt,
                            seq_bump_ag,
                            None,
                            cursor_committed,
                            verified_clean_epoch,
                        ));
                    };
                    let mut peeked_prompt_id: Option<String> = None;
                    if effects.should_drain_queued_prompt
                        && ag.archived_at.is_none()
                        && !has_pending_perms
                        && let Ok(Some(next_item)) = s.peek_next_queued_prompt(&aid_save)
                    {
                        // Peek read-only inside the cancellable ingestion await so aborting this
                        // task (e.g. via `stop_and_wait_driver`) can NEVER lose a queued user prompt.
                        peeked_prompt_id = Some(next_item.queue_id);
                    }
                    let pending_async = Self::compute_pending_async_work_in_store_for_host(
                        s,
                        &aid_save,
                        &ag.status,
                        Some(&grace_ids_save),
                        Some(&host_id_save),
                    );
                    let has_pending_async = pending_async.any();
                    let is_top_level_session = !ag.background && ag.parent_agent_id.is_none();
                    // Only emit `AttentionState::Finished` when no queued follow-up is about to run
                    // immediately, the turn is not conflict-fenced, and zero async dependencies
                    // (subagents, finish subscriptions, background tasks, timers, active goals) remain.
                    let session_settled_now = effects.should_mark_finished
                        && !conflict_fenced
                        && peeked_prompt_id.is_none()
                        && !has_pending_async;
                    let defer_finish_now = effects.should_mark_finished
                        && !conflict_fenced
                        && peeked_prompt_id.is_none()
                        && has_pending_async
                        && !ag.background;
                    let mut settled_preview = None;
                    if session_settled_now {
                        let _ = s.set_agent_attention(&aid_save, AttentionState::Finished);
                        ag.attention = AttentionState::Finished;
                        if is_top_level_session {
                            settled_preview = Self::extract_turn_completed_preview_from_store(
                                s,
                                &aid_save,
                                ag.task_summary.as_deref(),
                            );
                        }
                    }
                    ag.has_pending_async_work = ag.archived_at.is_none()
                        && !matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
                        && has_pending_async;
                    ag.waiting_on = if ag.archived_at.is_none()
                        && !matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
                    {
                        pending_async.waiting_on()
                    } else {
                        None
                    };
                    Ok((
                        saved_ev_opt,
                        seq_bump_ag,
                        Some(StatusCommitMeta {
                            agent: ag,
                            peeked_prompt_id,
                            session_settled_now,
                            defer_finish_now,
                            settled_preview,
                        }),
                        cursor_committed,
                        verified_clean_epoch,
                    ))
                })
                .await
            {
                Ok(tuple) => tuple,
                Err(err) => {
                    if !is_status_change {
                        self.slots.with_state_mut(agent_id, |st| {
                            st.failed_persist_turns
                                .insert(tid_for_err.unwrap_or_default());
                        });
                    }
                    if strict_persist {
                        return Err(err);
                    }
                    tracing::warn!(agent_id, %err, "Failed to persist driver timeline event");
                    return Ok((false, None));
                }
            };
        if let Some(saved_ev) = saved_ev_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(saved_ev.into()));
        }
        if let Some(mut ag) = seq_bump_ag {
            if let Some(phase) = derived_live_phase
                && ag.archived_at.is_none()
                && ag.status.is_foreground_busy()
            {
                self.sync_foreground_phase(agent_id, Some(phase));
            }
            let (pending, waiting_on) = self.cached_async_work_snapshot(&ag);
            ag.has_pending_async_work = pending;
            ag.waiting_on = waiting_on;
            ag.foreground_phase = self.cached_foreground_phase(&ag);
            let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
        }
        let drained_prompt = status_meta_opt
            .as_ref()
            .and_then(|meta| meta.peeked_prompt_id.clone());
        if effects.compact_after_idle && drained_prompt.is_none() {
            let mgr = Arc::clone(self);
            let id = agent_id.to_owned();
            tokio::spawn(async move {
                let home = mgr.home_dir.clone();
                if let Ok(Some(threshold)) = tokio::task::spawn_blocking(move || {
                    crate::DaemonPersistedConfig::load(&home).auto_compact_threshold_pct
                })
                .await
                {
                    let _ = mgr.compact_agent(&id, Some(threshold)).await;
                }
            });
        }
        if let Some(status_meta) = status_meta_opt {
            let StatusCommitMeta {
                agent: mut ag,
                peeked_prompt_id: _,
                session_settled_now,
                defer_finish_now,
                settled_preview,
            } = status_meta;
            if defer_finish_now {
                self.mark_deferred_finish(agent_id);
            } else if session_settled_now {
                self.cancel_deferred_finish(agent_id);
            }
            let is_terminal_or_archived = ag.archived_at.is_some()
                || matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. });
            ag.has_pending_async_work = !is_terminal_or_archived
                && (ag.has_pending_async_work || self.is_in_deferred_grace(agent_id));
            if is_terminal_or_archived {
                ag.waiting_on = None;
            }
            let next_phase = if !is_terminal_or_archived && ag.status.is_foreground_busy() {
                Some(orbit_protocol::ForegroundTurnPhase::Working)
            } else {
                None
            };
            self.sync_foreground_phase(agent_id, next_phase);
            ag.foreground_phase = next_phase;
            self.sync_async_work_cache(agent_id, ag.has_pending_async_work, ag.waiting_on);

            let auto_arch = ag.auto_archive && ag.archived_at.is_none() && drained_prompt.is_none();
            let ws_id = ag.workspace_id.clone();
            let finished_idle =
                effects.should_check_auto_archive && matches!(ag.status, AgentStatus::Idle);
            let ag_handle = ag.handle.clone();
            let ag_bg = ag.background;
            let ag_parent_id = ag.parent_agent_id.clone();
            let ag_settled = ag.archived_at.is_some()
                || matches!(ag.status, AgentStatus::Error { .. } | AgentStatus::Closed)
                || (matches!(ag.status, AgentStatus::Idle) && !ag.has_pending_async_work);
            let ag_is_now_active = ag.archived_at.is_none()
                && (ag.status.is_foreground_busy()
                    || matches!(ag.status, AgentStatus::AwaitingPermission { .. })
                    || ag.status.is_waiting());
            let ag_is_subagent = ag_parent_id.is_some();
            let is_top_level_session = !ag_bg && !ag_is_subagent;
            let ag_needs_auto_naming = effects.completed_running_turn
                && crate::workspace_organizer::needs_auto_naming(&ag);
            if effects.completed_running_turn || effects.preempted_running_turn {
                let (already_recorded, expected_turn_seq, fallback_turn_id) =
                    if effects.preempted_running_turn {
                        let already = self
                            .slots
                            .with_existing_state_mut(agent_id, |st| {
                                std::mem::replace(&mut st.turn_usage_recorded, false)
                            })
                            .unwrap_or(false);
                        (already, 0, effects.preempted_turn_id.clone())
                    } else {
                        self.slots
                            .with_existing_state_mut(agent_id, |st| {
                                (
                                    std::mem::replace(&mut st.turn_usage_recorded, false),
                                    st.telemetry.current_turn_seq(),
                                    st.telemetry
                                        .active_turn_id()
                                        .map(ToOwned::to_owned)
                                        .or_else(|| resolved_turn_id.clone()),
                                )
                            })
                            .unwrap_or((false, 0, resolved_turn_id.clone()))
                    };
                if !already_recorded {
                    let store_bg = Arc::clone(&self.store);
                    let aid_bg = agent_id.to_string();
                    let cwd_bg = ag.cwd.clone();
                    let home = self.home_dir.clone();
                    let broadcast = self.broadcast_tx.clone();
                    let slots_bg = Arc::clone(&self.slots);
                    let should_settle_telemetry = effects.completed_running_turn;
                    let provider_slug = ag.provider.slug().to_string();
                    let account_slot_bg = ag.account_slot_id().map(ToOwned::to_owned);
                    let effective_model = ag
                        .model
                        .as_deref()
                        .filter(|m| !m.trim().is_empty())
                        .unwrap_or(&provider_slug)
                        .to_string();
                    tokio::task::spawn_blocking(move || {
                        let now_ms = Utc::now().timestamp_millis();
                        let mut settled_with_usage = false;
                        if let Ok(events) = store_bg.fetch_recent_timeline(&aid_bg, 400) {
                            let slice = if effects.preempted_running_turn {
                                if let Some(last_prompt_idx) = events.iter().rposition(|ev| {
                                    matches!(ev.payload, TimelinePayload::UserPrompt { .. })
                                }) {
                                    let has_turn_output_after =
                                        events[last_prompt_idx + 1..].iter().any(|ev| {
                                            matches!(
                                                ev.payload,
                                                TimelinePayload::AssistantMessage { .. }
                                                    | TimelinePayload::AssistantThinking { .. }
                                                    | TimelinePayload::ToolCall { .. }
                                            )
                                        });
                                    if !has_turn_output_after && last_prompt_idx > 0 {
                                        &events[..last_prompt_idx]
                                    } else {
                                        &events[..]
                                    }
                                } else {
                                    &events[..]
                                }
                            } else {
                                &events[..]
                            };
                            let has_model_activity =
                                crate::usage::slice_has_latest_turn_model_activity(slice);
                            let (input_tokens, output_tokens) = if has_model_activity {
                                crate::usage::estimate_fallback_turn_tokens(slice)
                            } else {
                                (0, 0)
                            };
                            if has_model_activity && (input_tokens > 0 || output_tokens > 0) {
                                let (estimated_cost_usd, cache_savings_usd) =
                                    crate::usage::estimate_at(
                                        Some(&home),
                                        &provider_slug,
                                        &effective_model,
                                        [input_tokens, output_tokens, 0, 0],
                                        input_tokens,
                                    );
                                let settled_metrics = if should_settle_telemetry {
                                    slots_bg
                                        .with_existing_state_mut(&aid_bg, |st| {
                                            st.telemetry
                                                .on_turn_settled_if_seq(
                                                    expected_turn_seq,
                                                    super::telemetry::SettledTurnUsage {
                                                        input_tokens,
                                                        output_tokens,
                                                        cache_read_tokens: 0,
                                                        cache_write_tokens: 0,
                                                        inference_steps: None,
                                                        last_call_cache_hit_pct: None,
                                                        cache_reset_count: 0,
                                                        estimated_cost_usd,
                                                        cost_is_official: false,
                                                        is_estimated: true,
                                                        model: Some(effective_model.clone()),
                                                    },
                                                    now_ms,
                                                )
                                                .map(|turn_tel| {
                                                    let tid = st
                                                        .telemetry
                                                        .last_settled_turn_id()
                                                        .map(ToOwned::to_owned)
                                                        .or_else(|| fallback_turn_id.clone());
                                                    super::telemetry::timing_metrics_from_turn_telemetry(
                                                        &turn_tel,
                                                        orbit_store::UsageEntryKind::Primary,
                                                        tid,
                                                    )
                                                })
                                        })
                                        .flatten()
                                        .or_else(|| {
                                            Some(orbit_store::TurnTimingMetrics {
                                                is_estimated: true,
                                                entry_kind: orbit_store::UsageEntryKind::Primary,
                                                turn_id: fallback_turn_id.clone(),
                                                ..Default::default()
                                            })
                                        })
                                } else {
                                    Some(orbit_store::TurnTimingMetrics {
                                        is_estimated: true,
                                        entry_kind: orbit_store::UsageEntryKind::Primary,
                                        turn_id: fallback_turn_id.clone(),
                                        ..Default::default()
                                    })
                                };
                                let entry = orbit_protocol::UsageLedgerEntry {
                                    id: format!("ul_{}", Uuid::new_v4().simple()),
                                    agent_id: aid_bg.clone(),
                                    workspace_cwd: cwd_bg,
                                    provider: provider_slug.clone(),
                                    account_slot_id: account_slot_bg,
                                    model: effective_model.clone(),
                                    input_tokens,
                                    output_tokens,
                                    cache_read_tokens: 0,
                                    cache_write_tokens: 0,
                                    estimated_cost_usd,
                                    cache_savings_usd,
                                    recorded_at_ms: now_ms,
                                };
                                if let Err(err) = crate::usage::record_cost_with_metrics(
                                    &store_bg,
                                    &home,
                                    &entry,
                                    settled_metrics.as_ref(),
                                    &broadcast,
                                ) {
                                    tracing::warn!(%err,"Failed to persist usage");
                                } else if should_settle_telemetry {
                                    settled_with_usage = true;
                                    let totals_rev =
                                        store_bg.session_telemetry_totals_with_rev(&aid_bg).ok();
                                    let snap = slots_bg.with_existing_state_mut(&aid_bg, |st| {
                                        st.telemetry_provider_slug = Some(provider_slug.clone());
                                        st.telemetry_fallback_model = Some(effective_model.clone());
                                        if let Some((ref t, rev)) = totals_rev {
                                            super::telemetry::apply_cached_telemetry_totals(
                                                st,
                                                t.clone(),
                                                rev,
                                            );
                                        }
                                        super::telemetry::assemble_telemetry_snapshot(
                                            &aid_bg,
                                            Some(st),
                                            None,
                                            None,
                                            now_ms,
                                        )
                                    });
                                    if let Some(snap) = snap
                                        && broadcast.receiver_count() > 0
                                    {
                                        let _ = broadcast
                                            .send(DaemonBroadcast::SessionTelemetryUpdated(snap));
                                    }
                                }
                            }
                        }
                        if should_settle_telemetry && !settled_with_usage {
                            let snap = slots_bg
                                .with_existing_state_mut(&aid_bg, |st| {
                                    st.telemetry
                                        .on_turn_aborted_if_seq(expected_turn_seq, now_ms)
                                        .map(|turn_tel| {
                                            super::telemetry::assemble_telemetry_snapshot(
                                                &aid_bg,
                                                Some(st),
                                                None,
                                                Some(turn_tel),
                                                now_ms,
                                            )
                                        })
                                })
                                .flatten();
                            if let Some(snap) = snap
                                && broadcast.receiver_count() > 0
                            {
                                let _ =
                                    broadcast.send(DaemonBroadcast::SessionTelemetryUpdated(snap));
                            }
                        }
                    });
                }
                let prov_slug = ag.provider.slug().to_string();
                let payload = serde_json::json!({
                    "event": "turn_stop",
                    "agent_id": agent_id,
                    "workspace_id": &ag.workspace_id,
                    "cwd": &ag.cwd,
                    "provider": &prov_slug,
                    "title": &ag.title,
                    "session_settled": session_settled_now,
                    "has_pending_async_work": ag.has_pending_async_work,
                });
                let _ = self.hooks.dispatch_event_async_with_targets(
                    orbit_protocol::HookEventKind::TurnStop,
                    Some(PathBuf::from(&ag.cwd)),
                    vec![prov_slug],
                    payload,
                );

                // Dispatch `Notification("turn_completed")` hook ONLY when a top-level foreground
                // session genuinely settles (never for subagents, manual stops, or mid-handoff waits).
                if session_settled_now && is_top_level_session && drained_prompt.is_none() {
                    Self::spawn_turn_completed_notification_hook(
                        &self.hooks,
                        &ag,
                        settled_preview.clone(),
                    );
                }
            }
            let session_settled_evt =
                if session_settled_now && is_top_level_session && drained_prompt.is_none() {
                    Some(DaemonBroadcast::SessionSettled {
                        agent_id: ag.agent_id.clone(),
                        title: ag.title.clone(),
                        workspace_id: ag.workspace_id.clone(),
                        preview: settled_preview,
                    })
                } else {
                    None
                };
            let ag_status_is_idle = matches!(ag.status, AgentStatus::Idle);
            let ag_latest_seq = ag.latest_seq;
            let ag_has_pending_async_work = ag.has_pending_async_work;
            let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
            if let Some(settled_ev) = session_settled_evt {
                let _ = self.broadcast_tx.send(settled_ev);
            }

            // Close the tiny TOCTOU window where the last async dependency finished between
            // `with_store` and `mark_deferred_finish`: re-verify immediately once armed.
            if defer_finish_now {
                let aid_recheck = agent_id.to_string();
                let grace_ids_recheck = self.active_deferred_grace_ids();
                let host_id_recheck = self.host_id.clone();
                let still_pending_after_arm = self
                    .with_store(move |s| {
                        s.get_agent(&aid_recheck).ok().flatten().is_some_and(|a| {
                            Self::compute_pending_async_work_in_store_for_host(
                                s,
                                &aid_recheck,
                                &a.status,
                                Some(&grace_ids_recheck),
                                Some(&host_id_recheck),
                            )
                            .any()
                        })
                    })
                    .await
                    .unwrap_or(true);
                if !still_pending_after_arm {
                    self.on_async_dependency_settled(agent_id).await;
                }
            } else if effects.status_was_background_waiting && ag_status_is_idle {
                self.on_async_dependency_settled(agent_id).await;
            }

            if ag_settled {
                if let Some(ref parent_id) = ag_parent_id {
                    if let Some(timers) = self.conditional_timers().await {
                        let all_settled = self.are_all_subagents_settled_async(parent_id).await;
                        timers.notify_subagent_settled(parent_id, all_settled).await;
                    }
                    self.notify_ancestors_async_dependency_settled(parent_id)
                        .await;
                }
                if !ag_bg
                    && !ag_is_subagent
                    && let Some(timers) = self.conditional_timers().await
                {
                    timers.notify_workspace_peer_settled(&ws_id, agent_id).await;
                }
            } else if !effects.status_was_active_before
                && ag_is_now_active
                && let Some(ref parent_id) = ag_parent_id
            {
                self.refresh_ancestors_async_work_flag(parent_id).await;
            }

            if finished_idle && !ag_bg {
                if !ag_is_subagent {
                    let ws_id_fin = ws_id.clone();
                    let aid_fin = agent_id.to_string();
                    let who = ag_handle.clone().unwrap_or_else(|| "peer".to_string());
                    if let Ok(Some(ev)) = self
                        .with_store(move |s| {
                            let ws_opt = s.get_workspace(&ws_id_fin).ok().flatten();
                            let is_curated_ws = ws_opt.as_ref().is_some_and(|w| w.is_curated);
                            if !is_curated_ws {
                                return None;
                            }
                            let peer_count = s
                                .list_agents_filtered(Some(&ws_id_fin), false, false, None)
                                .map(|p| {
                                    p.into_iter()
                                        .filter(|a| a.parent_agent_id.is_none())
                                        .count()
                                })
                                .unwrap_or(0);
                            if peer_count < 2 {
                                return None;
                            }
                            let snippet = s
                                .last_assistant_message_text(&aid_fin)
                                .ok()
                                .flatten()
                                .map(|text| {
                                    let one_line: String =
                                        text.split_whitespace().collect::<Vec<_>>().join(" ");
                                    one_line.chars().take(110).collect::<String>()
                                })
                                .unwrap_or_else(|| "finished turn".into());
                            s.append_workspace_event(
                                &ws_id_fin,
                                Some(&aid_fin),
                                Some(&who),
                                WorkspaceEventKind::PeerFinished,
                                &format!("@{who} finished: {snippet}"),
                                None,
                            )
                            .ok()
                        })
                        .await
                    {
                        let _ = self
                            .broadcast_tx
                            .send(DaemonBroadcast::WorkspaceEventRecorded(ev));
                    }
                }

                // Bounded non-blocking Turn-1 AI auto-naming & semantic summary
                // (respects `orbit.title_locked = "1"` and `orbit.auto_named = "1"`).
                let auto_archive_hides_session = auto_arch && (!ag_is_subagent || ag_bg);
                if ag_needs_auto_naming && drained_prompt.is_none() && !auto_archive_hides_session {
                    let mgr_bg = Arc::clone(self);
                    let aid_bg = agent_id.to_string();
                    tokio::spawn(async move {
                        let _ = crate::workspace_organizer::auto_name_agent_after_first_turn(
                            &mgr_bg, &aid_bg,
                        )
                        .await;
                    });
                }
            }

            if let Some(peeked_queue_id) = drained_prompt {
                self.spawn_queued_prompt_drain(agent_id.to_string(), peeked_queue_id);
            } else if effects.should_check_auto_archive && auto_arch {
                let mgr = Arc::clone(self);
                let aid = agent_id.to_string();
                let hibernate_only = ag_is_subagent && !ag_bg;
                let settled_gen = expected_gen;
                let settled_seq = ag_latest_seq;
                let has_own_async_work = ag_has_pending_async_work;
                if !(hibernate_only && has_own_async_work) {
                    tokio::spawn(async move {
                        // Brief delay so finish subscriptions capture the settled snapshot first
                        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
                        if hibernate_only {
                            // Interactive child subagents are already hidden from the Sidebar
                            // (`SessionTier::Subagent`). Reclaim their idle resumable provider
                            // runtime on completion while keeping `archived_at = None` so their
                            // settled `Finished`/`Failed` outcome remains inspectable in the
                            // parent's Overview panel until the user explicitly archives them.
                            // Revalidate generation, sequence, resumability, and async obligations
                            // atomically so an immediate follow-up turn is never killed.
                            let aid_chk = aid.clone();
                            let ag_now = mgr
                                .with_store(move |s| s.get_agent(&aid_chk).ok().flatten())
                                .await
                                .ok()
                                .flatten();
                            let no_async_obligations = ag_now
                                .as_ref()
                                .is_some_and(|a| !mgr.cached_has_pending_async_work(a));
                            if no_async_obligations
                                && mgr.are_all_subagents_settled_async(&aid).await
                            {
                                let _ = mgr
                                    .close_idle_runtime_guarded(
                                        &aid,
                                        Some(settled_gen),
                                        Some(settled_seq),
                                        true,
                                    )
                                    .await;
                            }
                            return;
                        }
                        let _ = mgr.archive_agent(&aid).await;
                        let ws_id_chk = ws_id.clone();
                        let should_archive_wt = mgr
                            .with_store(move |s| {
                                s.get_workspace(&ws_id_chk)
                                    .ok()
                                    .flatten()
                                    .is_some_and(|ws| {
                                        ws.is_worktree
                                            && s.list_agents_filtered(
                                                Some(&ws_id_chk),
                                                false,
                                                true,
                                                None,
                                            )
                                            .map(|a| a.is_empty())
                                            .unwrap_or(false)
                                    })
                            })
                            .await
                            .unwrap_or(false);
                        if should_archive_wt {
                            let _ = mgr.archive_workspace(&ws_id).await;
                        }
                    });
                }
            } else if ag_status_is_idle && self.has_pending_account_slot_switch(agent_id) {
                let mgr = Arc::clone(self);
                let aid = agent_id.to_string();
                tokio::spawn(async move {
                    let _ = mgr.apply_pending_account_slot_switch_if_any(&aid).await;
                });
            }
        }
        Ok((cursor_committed, verified_clean_epoch))
    }

    /// Spawn the single shared queued-prompt auto-drain path (used after turn settlement in
    /// `ingest` and after `InterruptNow` mid-turn account switches that bypass `ingest`).
    pub(super) fn spawn_queued_prompt_drain(
        self: &Arc<Self>,
        agent_id: String,
        peeked_queue_id: String,
    ) {
        let mgr = Arc::clone(self);
        tokio::spawn(async move {
            if mgr.has_pending_human_gates(&agent_id).await
                || mgr
                    .slots
                    .with_existing_state(&agent_id, |st| st.suppress_auto_drain)
                    .unwrap_or(false)
            {
                return;
            }
            let _ = mgr
                .apply_pending_account_slot_switch_if_any(&agent_id)
                .await;
            let aid_peek = agent_id.clone();
            let qid_peek = peeked_queue_id.clone();
            let peeked = mgr
                .with_store(move |s| {
                    let ag = s.get_agent(&aid_peek).ok().flatten()?;
                    if ag.archived_at.is_some()
                        || ag.status.is_foreground_busy()
                        || matches!(
                            ag.status,
                            AgentStatus::AwaitingPermission { .. } | AgentStatus::Error { .. }
                        )
                    {
                        return None;
                    }
                    let item = s.peek_queued_prompt(&aid_peek, &qid_peek).ok().flatten()?;
                    Some((item, ag))
                })
                .await
                .ok()
                .flatten();
            let Some((peeked_item, existing_ag)) = peeked else {
                return;
            };

            // Preflight `PrePromptSubmit` hook BEFORE consuming the queued prompt so a
            // blocked hook preserves the prompt intact for the user.
            let checked_prompt = match mgr
                .run_pre_prompt_submit_hook(
                    &agent_id,
                    Some(&existing_ag),
                    peeked_item.wire_prompt.clone(),
                )
                .await
            {
                Ok(p) => p,
                Err(e) => {
                    tracing::warn!(
                        agent_id = %agent_id,
                        queue_id = %peeked_queue_id,
                        error = %e,
                        "PrePromptSubmit hook blocked auto-drain of queued prompt"
                    );
                    let aid_notice = agent_id.clone();
                    let msg = format!("Queued prompt paused: {e}");
                    if let Ok(Ok(ev)) = mgr
                        .with_store(move |s| {
                            s.append_timeline_event(
                                &aid_notice,
                                1,
                                None,
                                TimelinePayload::Notice {
                                    level: "warning".into(),
                                    message: msg,
                                },
                            )
                        })
                        .await
                    {
                        let _ = mgr
                            .broadcast_tx
                            .send(DaemonBroadcast::TimelineLive(ev.into()));
                    }
                    return;
                }
            };

            let switch_lock = {
                let slot = mgr.slots.get_or_create(&agent_id);
                Arc::clone(&slot.account_switch_lock)
            };
            let switch_guard = switch_lock.lock().await;
            let _ = mgr
                .apply_pending_account_slot_switch_locked(&agent_id, &switch_guard)
                .await;

            // Ensure the provider driver is live BEFORE consuming the SQLite queue row so
            // transient resume failures never drop the queued prompt.
            if let Err(e) = mgr.get_or_resume_driver(&agent_id).await {
                tracing::warn!(
                    agent_id = %agent_id,
                    queue_id = %peeked_queue_id,
                    error = %e,
                    "Failed ensuring driver ready before auto-draining queued prompt; keeping prompt queued"
                );
                return;
            }

            // Re-check gates and foreground-idle atomically right before taking the row.
            if mgr.has_pending_human_gates(&agent_id).await
                || mgr
                    .slots
                    .with_existing_state(&agent_id, |st| st.suppress_auto_drain)
                    .unwrap_or(false)
            {
                return;
            }
            let aid_claim = agent_id.clone();
            let qid_claim = peeked_queue_id.clone();
            let claimed = {
                let queue_lock = mgr.agent_queue_lock(&agent_id).await;
                let _queue_guard = queue_lock.lock().await;
                mgr.with_store(move |s| {
                    let Some(ag) = s.get_agent(&aid_claim).ok().flatten() else {
                        return (None, None);
                    };
                    if ag.archived_at.is_some()
                        || ag.status.is_foreground_busy()
                        || matches!(
                            ag.status,
                            AgentStatus::AwaitingPermission { .. } | AgentStatus::Error { .. }
                        )
                    {
                        return (None, None);
                    }
                    let item = s.take_queued_prompt(&aid_claim, &qid_claim).ok().flatten();
                    if item.is_none() {
                        return (None, None);
                    }
                    let _ = s.set_agent_attention(&aid_claim, AttentionState::None);
                    let _ = s.touch_agent_activity(&aid_claim, Utc::now());
                    let refreshed = s.get_agent(&aid_claim).ok().flatten();
                    (item, refreshed)
                })
                .await
                .unwrap_or((None, None))
            };
            let (Some(next_item), refreshed_ag) = claimed else {
                return;
            };
            if let Some(refreshed) = refreshed_ag {
                let _ = mgr
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(refreshed));
            }
            if orbit_protocol::badges_require_plan_mode(&next_item.badges)
                && let Err(e) = mgr.enter_slash_plan_mode(&agent_id).await
            {
                drop(switch_guard);
                tracing::warn!(
                    agent_id = %agent_id,
                    queue_id = %next_item.queue_id,
                    error = %e,
                    "Failed locking Plan mode before draining queued /plan prompt; re-queuing at front"
                );
                let aid_requeue = agent_id.clone();
                let restore_item = next_item;
                let restored_opt = {
                    let queue_lock = mgr.agent_queue_lock(&agent_id).await;
                    let _queue_guard = queue_lock.lock().await;
                    mgr.with_store(move |s| {
                        let _ = s.requeue_agent_prompt_front(&aid_requeue, &restore_item);
                        s.get_agent(&aid_requeue).ok().flatten()
                    })
                    .await
                    .ok()
                    .flatten()
                };
                if let Some(restored_ag) = restored_opt {
                    let _ = mgr
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(restored_ag));
                }
                return;
            }
            let drained_slash_goal = crate::server::session::extract_slash_goal_objective(
                &next_item.badges,
                Some(&next_item.display_prompt),
                &checked_prompt,
            );
            let dispatch_res = mgr
                .dispatch_user_prompt_with_handoff(
                    &agent_id,
                    checked_prompt,
                    Some(next_item.display_prompt.clone()),
                    next_item.badges.clone(),
                    None,
                    ActiveTurnBehavior::Steer,
                    Some(format!("u_q_{}", next_item.queue_id)),
                    false,
                    true,
                )
                .await;
            drop(switch_guard);
            if dispatch_res.is_ok()
                && let Some(goal_obj) = drained_slash_goal
            {
                mgr.activate_slash_goal_if_needed(&agent_id, goal_obj).await;
            }
            if let Err(e) = dispatch_res {
                tracing::warn!(
                    agent_id = %agent_id,
                    queue_id = %next_item.queue_id,
                    error = %e,
                    "Failed auto-draining daemon queued prompt; re-queuing at front"
                );
                let aid_requeue = agent_id.clone();
                let restore_item = next_item;
                let restored_opt = {
                    let queue_lock = mgr.agent_queue_lock(&agent_id).await;
                    let _queue_guard = queue_lock.lock().await;
                    mgr.with_store(move |s| {
                        let _ = s.requeue_agent_prompt_front(&aid_requeue, &restore_item);
                        s.get_agent(&aid_requeue).ok().flatten()
                    })
                    .await
                    .ok()
                    .flatten()
                };
                if let Some(restored_ag) = restored_opt {
                    let _ = mgr
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(restored_ag));
                }
            }
        });
    }
}
