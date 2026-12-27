//! Driver event persistence, shim cursor advancement, and generation shutdown.

#[allow(unused_imports)]
use super::*;

/// Per-generation ingest loop context unifying event persistence, multi-failure
/// [`ControlSettlementFence`] tracking, gap rebuild commits, and consumer shim-cursor advancement.
pub(super) struct IngestLoopCtx {
    pub(super) mgr: Arc<AgentOrchestrator>,
    pub(super) ag_id: String,
    pub(super) expected_gen: u64,
    pub(super) shim_gen_id: String,
    pub(super) persist_error_latched: Arc<std::sync::atomic::AtomicBool>,
    pub(super) control_settlement_fence: Arc<ControlSettlementFence>,
    pub(super) persisted_shim_seq: Arc<AtomicU64>,
    pub(super) deferred_shim_seq: Arc<AtomicU64>,
    pub(super) ingest_progress: Arc<AtomicU64>,
    pub(super) last_persisted_shim_seq: u64,
    pub(super) clean_journal_epoch: u64,
}

impl IngestLoopCtx {
    fn pending_journal_cleanup_spec(&self) -> Option<(PathBuf, String)> {
        let cur_epoch = orbit_providers::driver::attribution_journal_epoch();
        if self.clean_journal_epoch == cur_epoch {
            None
        } else {
            Some((
                self.mgr.spill_dir(),
                pending_attribution_journal_prefix(&self.ag_id, &self.shim_gen_id),
            ))
        }
    }

    async fn eligible_fused_cursor_seq(&mut self, seq: u64) -> Option<u64> {
        if seq == 0 {
            return None;
        }
        #[cfg(test)]
        if self.mgr.ingest_boundary_delay.read().await.is_some() {
            return None;
        }
        let observed_persisted = self
            .persisted_shim_seq
            .load(Ordering::Acquire)
            .max(self.last_persisted_shim_seq);
        self.last_persisted_shim_seq = observed_persisted;
        if seq <= observed_persisted
            || self.control_settlement_fence.blocks_cursor(seq)
            || self.persist_error_latched.load(Ordering::Acquire)
            || self.mgr.has_active_gap_rebuild(&self.ag_id)
        {
            return None;
        }
        let tracker = self.mgr.unfinalized_prompts.read().await;
        if tracker.has_in_flight_prompt_for_agent(&self.ag_id)
            || tracker
                .buffered_events
                .keys()
                .any(|(aid, _)| aid == &self.ag_id)
        {
            return None;
        }
        Some(seq)
    }

    async fn commit_shim_cursor_if_durable(&mut self, seq: u64) {
        #[cfg(test)]
        if let Some(delay) = *self.mgr.ingest_boundary_delay.read().await {
            tokio::time::sleep(delay).await;
        }
        let observed_persisted = self
            .persisted_shim_seq
            .load(Ordering::Acquire)
            .max(self.last_persisted_shim_seq);
        self.last_persisted_shim_seq = observed_persisted;
        if self.control_settlement_fence.blocks_cursor(seq) {
            self.deferred_shim_seq.fetch_max(seq, Ordering::Release);
            return;
        }
        if seq <= observed_persisted
            || self.persist_error_latched.load(Ordering::Acquire)
            || self.mgr.has_active_gap_rebuild(&self.ag_id)
        {
            if self.mgr.has_active_gap_rebuild(&self.ag_id) {
                self.deferred_shim_seq.fetch_max(seq, Ordering::Release);
            }
            return;
        }
        if self.mgr.current_generation(&self.ag_id).await != self.expected_gen {
            return;
        }
        // R17-05: Stamp `source_shim_seq` & `source_shim_gen` onto any buffered events pushed from
        // this frame before `ShimFrameBoundary { seq }` arrived, refreshing SQLite
        // `pending_turn_replay_tail` if disk spill was unwritable.
        if seq > 0 {
            let spill_dir = self.mgr.spill_dir();
            let to_mirror = {
                let mut tracker = self.mgr.unfinalized_prompts.write().await;
                tracker.stamp_unstamped_shim_frame(&spill_dir, &self.ag_id, seq, &self.shim_gen_id)
            };
            for (mid_fb, tid_fb, req_count, recs) in to_mirror {
                let aid_fb = self.ag_id.clone();
                let _ = self
                    .mgr
                    .try_store(move |s| {
                        s.persist_turn_replay_tail_fallback(
                            &aid_fb, &mid_fb, &tid_fb, req_count, &recs,
                        )
                    })
                    .await;
            }
        }
        let has_unfinalized = {
            let tracker = self.mgr.unfinalized_prompts.read().await;
            if tracker.has_unflushed_in_memory_events(&self.ag_id) {
                // R14-04 / R15-05: Record the highest contiguous boundary blocked behind
                // unflushed in-memory events while STILL holding `unfinalized_prompts.read()`,
                // so Phase C3a commits it atomically once those events finish committing.
                self.deferred_shim_seq.fetch_max(seq, Ordering::Release);
                self.ingest_progress.fetch_add(1, Ordering::Release);
                return;
            }
            tracker.has_unfinalized_for_agent(&self.ag_id)
        };
        let aid_cur = self.ag_id.clone();
        let sgen_cur = self.shim_gen_id.clone();
        let journal_spec = self.pending_journal_cleanup_spec();
        enum CursorAdvanceOutcome {
            Advanced(Option<u64>),
            Unchanged,
            Deferred,
        }
        match self
            .mgr
            .try_store(move |s| -> anyhow::Result<CursorAdvanceOutcome> {
                // R15-03: Once every event up to `seq` is durably on disk (`.jsonl` + atomic
                // `.manifest.json`, zero unflushed RAM events) AND every pending dispatch is
                // durably `'delivered'` in SQLite, advance `shim_cursor` immediately so cold
                // reattach NEVER replays already-spilled frames from an older unfinalized turn A
                // into a newer active turn B!
                if has_unfinalized && s.has_unverified_pending_prompt_dispatch(&aid_cur)? {
                    return Ok(CursorAdvanceOutcome::Deferred);
                }
                if s.set_agent_shim_cursor_for_generation(&aid_cur, &sgen_cur, seq)? {
                    let verified_clean_epoch =
                        if let Some((ref spill_dir, ref prefix)) = journal_spec {
                            let epoch_before =
                                orbit_providers::driver::attribution_journal_epoch();
                            let (_, remaining) = orbit_providers::driver::cleanup_confirmed_attribution_journals_with_remaining(
                                spill_dir, prefix, seq,
                            );
                            let epoch_after =
                                orbit_providers::driver::attribution_journal_epoch();
                            (remaining == 0 && epoch_before == epoch_after).then_some(epoch_before)
                        } else {
                            None
                        };
                    Ok(CursorAdvanceOutcome::Advanced(verified_clean_epoch))
                } else {
                    Ok(CursorAdvanceOutcome::Unchanged)
                }
            })
            .await
        {
            Ok(CursorAdvanceOutcome::Advanced(verified_clean_epoch)) => {
                self.persisted_shim_seq.fetch_max(seq, Ordering::Release);
                self.last_persisted_shim_seq = seq;
                if let Some(ep) = verified_clean_epoch {
                    self.clean_journal_epoch = ep;
                }
                self.ingest_progress.fetch_add(1, Ordering::Release);
            }
            Ok(CursorAdvanceOutcome::Unchanged) => {
                if self.mgr.current_generation(&self.ag_id).await == self.expected_gen {
                    self.last_persisted_shim_seq = self
                        .persisted_shim_seq
                        .load(Ordering::Acquire)
                        .max(self.last_persisted_shim_seq);
                }
                self.ingest_progress.fetch_add(1, Ordering::Release);
            }
            Ok(CursorAdvanceOutcome::Deferred) | Err(_) => {
                self.deferred_shim_seq.fetch_max(seq, Ordering::Release);
                self.ingest_progress.fetch_add(1, Ordering::Release);
            }
        }
    }

    async fn commit_frame_boundary(&mut self, seq: u64, boundary_label: &'static str) {
        self.mgr
            .note_verified_frame_for_gap_rebuilds(&self.ag_id, seq);
        if let Err(err) = self
            .mgr
            .try_commit_any_ready_gap_rebuilds(&self.ag_id, seq, self.expected_gen, None)
            .await
        {
            tracing::warn!(
                agent_id = %self.ag_id,
                %err,
                "Failed atomic gap-turn rebuild commit on {boundary_label}; keeping gap protection latched"
            );
            self.persist_error_latched.store(true, Ordering::Release);
        }
        self.commit_shim_cursor_if_durable(seq).await;
    }

    async fn ingest_sequenced_event(
        &mut self,
        event: DriverEvent,
        source_seq: u64,
        boundary_seq: u64,
        err_label: &'static str,
        boundary_label: &'static str,
    ) {
        if matches!(event, DriverEvent::ReattachFrameConflict { .. }) {
            self.persist_error_latched.store(true, Ordering::Release);
        }
        if let DriverEvent::ControlSettlementFailed { frame_seq, .. } = event {
            self.control_settlement_fence.record_failure(frame_seq);
        }
        let cleared_fence = match event {
            DriverEvent::ControlSettlementCleared { frame_seq } => Some(frame_seq),
            _ => None,
        };
        self.ingest_pending_tail_event(event, source_seq, err_label)
            .await;
        if let Some(cleared_seq) = cleared_fence
            && self.control_settlement_fence.clear_failure(cleared_seq)
        {
            self.mgr
                .settle_deferred_shim_cursor_if_clear(&self.ag_id)
                .await;
        }
        self.ingest_progress.fetch_add(1, Ordering::Release);
        if boundary_seq > 0 {
            self.commit_frame_boundary(boundary_seq, boundary_label)
                .await;
        }
    }

    async fn ingest_pending_tail_event(
        &mut self,
        event: DriverEvent,
        source_seq: u64,
        err_label: &'static str,
    ) {
        let _ = self
            .ingest_pending_tail_event_with_cursor(event, source_seq, None, err_label)
            .await;
    }

    async fn ingest_pending_tail_event_with_cursor(
        &mut self,
        event: DriverEvent,
        source_seq: u64,
        fused_cursor_seq: Option<u64>,
        err_label: &'static str,
    ) -> bool {
        let journal_spec = if fused_cursor_seq.is_some() {
            self.pending_journal_cleanup_spec()
        } else {
            None
        };
        match Box::pin(
            self.mgr
                .ingest_driver_event_checked_with_shim_source_and_cursor(
                    &self.ag_id,
                    self.expected_gen,
                    event,
                    source_seq,
                    &self.shim_gen_id,
                    fused_cursor_seq,
                    journal_spec,
                ),
        )
        .await
        {
            Ok((cursor_committed, verified_clean_epoch)) => {
                if cursor_committed && let Some(seq) = fused_cursor_seq {
                    self.persisted_shim_seq.fetch_max(seq, Ordering::Release);
                    self.last_persisted_shim_seq = seq;
                    if let Some(ep) = verified_clean_epoch {
                        self.clean_journal_epoch = ep;
                    }
                    self.ingest_progress.fetch_add(1, Ordering::Release);
                    return true;
                }
                false
            }
            Err(err) => {
                tracing::warn!(
                    agent_id = %self.ag_id,
                    %err,
                    "Failed to persist {err_label}; freezing shim cursor watermark"
                );
                self.persist_error_latched.store(true, Ordering::Release);
                false
            }
        }
    }
}

impl AgentOrchestrator {
    pub(super) fn spawn_ingest_loop(
        ctx: IngestLoopCtx,
        mut evt_rx: mpsc::Receiver<DriverEvent>,
        boundary: crate::sandbox::Boundary,
        done_notify: Arc<tokio::sync::Notify>,
    ) -> tokio::task::JoinHandle<()> {
        tokio::spawn(async move {
            let _boundary = boundary;
            const STREAM_COALESCE_WINDOW: std::time::Duration =
                std::time::Duration::from_millis(65);
            let mut stream_buf = StreamingEventBuffer::default();
            let mut current_shim_frame_seq: u64 = 0;
            let sleep = tokio::time::sleep(STREAM_COALESCE_WINDOW);
            tokio::pin!(sleep);

            let mut ctx = ctx;
            let mgr = Arc::clone(&ctx.mgr);
            let ag_id = ctx.ag_id.clone();
            let expected_gen = ctx.expected_gen;

            loop {
                tokio::select! {
                    biased;
                    maybe_evt = evt_rx.recv() => {
                        match maybe_evt {
                            Some(evt) => {
                                ctx.ingest_progress.fetch_add(1, Ordering::Release);
                                if ctx.mgr.current_generation(&ctx.ag_id).await != expected_gen {
                                    stream_buf.clear();
                                    continue;
                                }
                                let was_empty = stream_buf.is_empty();
                                match stream_buf.push(evt, current_shim_frame_seq) {
                                    StreamPushOutcome::ShimBegin(seq) => {
                                        current_shim_frame_seq = seq;
                                        ctx.mgr.note_verified_frame_for_gap_rebuilds(&ctx.ag_id, seq);
                                    }
                                    StreamPushOutcome::Buffered => {
                                        if was_empty && !stream_buf.is_empty() {
                                            sleep.as_mut().reset(
                                                tokio::time::Instant::now() + STREAM_COALESCE_WINDOW,
                                            );
                                        }
                                    }
                                    StreamPushOutcome::ShimBoundary(seq) => {
                                        current_shim_frame_seq = current_shim_frame_seq.max(seq);
                                        ctx.commit_frame_boundary(seq, "frame boundary").await;
                                    }
                                    StreamPushOutcome::PassThrough {
                                        current,
                                        current_source_seq,
                                    } => {
                                        ctx.ingest_sequenced_event(
                                            *current,
                                            current_source_seq,
                                            0,
                                            "driver telemetry event",
                                            "telemetry boundary",
                                        )
                                        .await;
                                    }
                                    StreamPushOutcome::FlushAndIngest {
                                        flushed,
                                        flushed_shim_seq,
                                        flushed_source_seq,
                                        current,
                                        after_current_shim_seq,
                                        current_source_seq,
                                    } => {
                                        if !stream_buf.is_empty() {
                                            sleep.as_mut().reset(
                                                tokio::time::Instant::now()
                                                    + STREAM_COALESCE_WINDOW,
                                            );
                                        }
                                        if let Some(prev) = flushed {
                                            let prev_src = if flushed_source_seq > 0 {
                                                flushed_source_seq
                                            } else {
                                                flushed_shim_seq
                                            };
                                            ctx.ingest_sequenced_event(
                                                *prev,
                                                prev_src,
                                                flushed_shim_seq,
                                                "flushed streaming event",
                                                "flushed boundary",
                                            )
                                            .await;
                                        } else {
                                            ctx.ingest_progress.fetch_add(1, Ordering::Release);
                                            if flushed_shim_seq > 0 {
                                                ctx.commit_frame_boundary(
                                                    flushed_shim_seq,
                                                    "flushed boundary",
                                                )
                                                .await;
                                            }
                                        }
                                        let curr_src = if current_source_seq > 0 {
                                            current_source_seq
                                        } else {
                                            after_current_shim_seq
                                        };
                                        ctx.ingest_sequenced_event(
                                            *current,
                                            curr_src,
                                            after_current_shim_seq,
                                            "driver timeline event",
                                            "current boundary",
                                        )
                                        .await;
                                    }
                                }
                            }
                            None => {
                                ctx.ingest_progress.fetch_add(1, Ordering::Release);
                                let (maybe_pending, pending_seq, pending_src_seq) =
                                    stream_buf.take();
                                let mut cursor_committed = false;
                                if let Some(pending) = maybe_pending
                                    && ctx.mgr.current_generation(&ctx.ag_id).await == expected_gen
                                {
                                    let fused_cursor =
                                        ctx.eligible_fused_cursor_seq(pending_seq).await;
                                    let eff_src = if pending_src_seq > 0 {
                                        pending_src_seq
                                    } else {
                                        pending_seq
                                    };
                                    cursor_committed = ctx
                                        .ingest_pending_tail_event_with_cursor(
                                            pending,
                                            eff_src,
                                            fused_cursor,
                                            "final buffered driver event on EOF",
                                        )
                                        .await;
                                }
                                if pending_seq > 0 && !cursor_committed {
                                    ctx.commit_shim_cursor_if_durable(pending_seq).await;
                                }
                                break;
                            }
                        }
                    }
                    _ = &mut sleep, if !stream_buf.is_empty() => {
                        let (maybe_pending, pending_seq, pending_src_seq) = stream_buf.take();
                        if let Some(pending) = maybe_pending
                            && ctx.mgr.current_generation(&ctx.ag_id).await == expected_gen
                        {
                            let fused_cursor = ctx.eligible_fused_cursor_seq(pending_seq).await;
                            let eff_src = if pending_src_seq > 0 {
                                pending_src_seq
                            } else {
                                pending_seq
                            };
                            let cursor_committed = ctx
                                .ingest_pending_tail_event_with_cursor(
                                    pending,
                                    eff_src,
                                    fused_cursor,
                                    "coalesced streaming event",
                                )
                                .await;
                            ctx.ingest_progress.fetch_add(1, Ordering::Release);
                            if pending_seq > 0 && !cursor_committed {
                                ctx.commit_shim_cursor_if_durable(pending_seq).await;
                            }
                        }
                    }
                }
            }
            // R13-01: Clear live-turn / pending gates / keep-awake BEFORE removing the entry from
            // `live_agents` and notifying `done_notify`, so `get_or_resume_driver` sees fully
            // drained & cleaned state the instant `live_agents` no longer contains `expected_gen`
            // or `done_notify` wakes.
            if mgr.current_generation(&ag_id).await == expected_gen {
                mgr.unfinalized_prompts
                    .write()
                    .await
                    .clear_live_turn(&ag_id);
                mgr.clear_pending_requests(&ag_id).await;
                mgr.keep_awake.mark_agent_idle(&ag_id);
            }
            let mut live_guard = mgr.live_agents.write().await;
            if live_guard
                .get(&ag_id)
                .is_some_and(|e| e.generation == expected_gen)
            {
                live_guard.remove(&ag_id);
            }
            drop(live_guard);
            mgr.slots.with_existing_state_mut(&ag_id, |st| {
                if st
                    .live_shim_instance
                    .as_ref()
                    .is_some_and(|(g, _)| *g == expected_gen)
                {
                    st.live_shim_instance = None;
                }
                if st
                    .driver_readiness
                    .as_ref()
                    .is_some_and(|(g, _)| *g == expected_gen)
                {
                    st.driver_readiness = None;
                }
            });
            if mgr.current_generation(&ag_id).await == expected_gen {
                let primary = mgr.shim_socket_path("a", &ag_id).ok();
                let legacy = mgr.legacy_shim_socket_path("agent", &ag_id);
                let mut shim_still_alive = primary
                    .as_ref()
                    .is_some_and(|p| orbit_shim::is_recorded_shim_alive(p))
                    || orbit_shim::is_recorded_shim_alive(&legacy);
                // Cover brief teardown race where the shim closes client sockets milliseconds
                // before the process exits and removes its `.pid` sidecar.
                for _ in 0..5 {
                    if !shim_still_alive || mgr.current_generation(&ag_id).await != expected_gen {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    shim_still_alive = primary
                        .as_ref()
                        .is_some_and(|p| orbit_shim::is_recorded_shim_alive(p))
                        || orbit_shim::is_recorded_shim_alive(&legacy);
                }
                if !shim_still_alive && mgr.current_generation(&ag_id).await == expected_gen {
                    mgr.cancel_pending_permissions_and_questions(&ag_id).await;
                    mgr.clear_pending_requests(&ag_id).await;
                    mgr.keep_awake.mark_agent_idle(&ag_id);
                    mgr.cancel_deferred_finish(&ag_id);
                    mgr.sync_async_work_cache(&ag_id, false, None);
                    let aid_orphan = ag_id.clone();
                    if let Ok((updated_opt, settled_subs, parent_fallback)) = mgr
                        .with_store(move |s| {
                            if let Ok(stale_bg) = s.list_running_background_tool_calls(&aid_orphan)
                                && !stale_bg.is_empty()
                            {
                                let settlements: Vec<(String, ToolCallStatus)> = stale_bg
                                    .into_iter()
                                    .map(|(cid, _, _)| (cid, ToolCallStatus::Failed))
                                    .collect();
                                let _ = s
                                    .settle_timeline_tool_calls_in_place(&aid_orphan, &settlements);
                            }
                            let settled_subs = s
                                .settle_running_provider_subagents_for_agent(
                                    &aid_orphan,
                                    orbit_protocol::ProviderSubagentStatus::Failed,
                                )
                                .unwrap_or_default();
                            let Some(ag) = s.get_agent(&aid_orphan).ok().flatten() else {
                                return (None, settled_subs, None);
                            };
                            let parent_id = ag.parent_agent_id.clone();
                            let transient = matches!(
                                ag.status,
                                AgentStatus::Running { .. }
                                    | AgentStatus::Initializing
                                    | AgentStatus::AwaitingPermission { .. }
                                    | AgentStatus::AutonomousWakeup { .. }
                                    | AgentStatus::Waiting { .. }
                            );
                            if !transient && ag.attention != AttentionState::Permission {
                                return (None, settled_subs, parent_id);
                            }
                            if transient {
                                let _ = s.update_agent_status(&aid_orphan, &AgentStatus::Closed);
                            }
                            let _ = Self::clear_permission_attention_in_store(s, &aid_orphan);
                            let _ = s.clear_pending_permission_requests_for_agent(&aid_orphan);
                            (
                                s.get_agent(&aid_orphan).ok().flatten(),
                                settled_subs,
                                parent_id,
                            )
                        })
                        .await
                    {
                        let had_settled_subs = !settled_subs.is_empty();
                        mgr.broadcast_settled_provider_subagents(&ag_id, settled_subs)
                            .await;
                        if let Some(updated) = updated_opt {
                            let parent_id = updated.parent_agent_id.clone();
                            let ws_id = updated.workspace_id.clone();
                            let _ = mgr
                                .broadcast_tx
                                .send(DaemonBroadcast::AgentUpdated(updated));
                            if let Some(timers) = mgr.conditional_timers().await {
                                if let Some(ref pid) = parent_id {
                                    let all_settled =
                                        mgr.are_all_subagents_settled_async(pid).await;
                                    timers.notify_subagent_settled(pid, all_settled).await;
                                }
                                timers.notify_workspace_peer_settled(&ws_id, &ag_id).await;
                            }
                            if let Some(ref pid) = parent_id {
                                mgr.notify_ancestors_async_dependency_settled(pid).await;
                            }
                        } else if had_settled_subs && let Some(ref pid) = parent_fallback {
                            mgr.notify_ancestors_async_dependency_settled(pid).await;
                        }
                    }
                }
            }
            done_notify.notify_waiters();
        })
    }
}
