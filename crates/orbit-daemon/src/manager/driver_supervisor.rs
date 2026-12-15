//! Driver spawn, cold shim reattach hydration, attribution validation, and ingest loop supervision.

#[allow(unused_imports)]
use super::*;

pub(super) fn pending_attribution_journal_prefix(
    agent_id: &str,
    shim_generation_id: &str,
) -> String {
    let hash = spill_stem(agent_id, shim_generation_id);
    format!("pending_attr_{hash}")
}

/// Strictly verifies EVERY record in a shim control-response ledger file against the complete
/// 6-tuple `(agent_id, shim_generation_id, shim_instance_id, op_id, sub_index, rpc_key)` in
/// SQLite BEFORE migrating any legacy `(raw + .seal)` pair, settling any operation, or pruning
/// disk files (`R44-02`).
pub(super) fn validate_shim_control_response_records_against_store(
    store: &orbit_store::OrbitStore,
    agent_id: &str,
    shim_generation_id: Option<&str>,
    shim_instance_id: &str,
    records: &[orbit_shim::ShimControlResponseRecord],
) -> std::io::Result<()> {
    let norm_inst = shim_instance_id.trim();
    for rec in records {
        let rk = rec.control_rpc_key.trim();
        let rec_inst = rec.shim_instance_id.trim();
        let Some((cwid_inst, cwid_op_id, cwid_sub_index, cwid_rk)) =
            orbit_shim::parse_control_write_id(&rec.control_write_id)
        else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "shim control-response record missing or malformed control_write_id",
            ));
        };
        if rec_inst != norm_inst || cwid_inst != norm_inst || cwid_rk != rk {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "shim control-response record physical instance or rpc_key mismatch",
            ));
        }
        let expected_cwid = orbit_providers::driver::control_write_idempotency_key(
            &cwid_inst,
            &cwid_op_id,
            cwid_sub_index,
            &cwid_rk,
        );
        if rec.control_write_id.trim() != expected_cwid {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "shim control-response record non-canonical control_write_id",
            ));
        }
        let binding_ok = store
            .verify_control_op_item_binding(
                &cwid_op_id,
                cwid_sub_index,
                agent_id,
                shim_generation_id,
                norm_inst,
                &cwid_rk,
            )
            .map_err(|e| {
                std::io::Error::other(format!("shim control-response binding query failed: {e}"))
            })?;
        if !binding_ok {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "shim control-response record failed SQLite 6-tuple operation binding check",
            ));
        }
    }
    Ok(())
}

/// Per-generation ingest loop context unifying event persistence, multi-failure
/// [`ControlSettlementFence`] tracking, gap rebuild commits, and consumer shim-cursor advancement.
struct IngestLoopCtx {
    mgr: Arc<AgentOrchestrator>,
    ag_id: String,
    expected_gen: u64,
    shim_gen_id: String,
    persist_error_latched: Arc<std::sync::atomic::AtomicBool>,
    control_settlement_fence: Arc<ControlSettlementFence>,
    persisted_shim_seq: Arc<AtomicU64>,
    deferred_shim_seq: Arc<AtomicU64>,
    ingest_progress: Arc<AtomicU64>,
    last_persisted_shim_seq: u64,
}

impl IngestLoopCtx {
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
        enum CursorAdvanceOutcome {
            Advanced,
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
                    Ok(CursorAdvanceOutcome::Advanced)
                } else {
                    Ok(CursorAdvanceOutcome::Unchanged)
                }
            })
            .await
        {
            Ok(CursorAdvanceOutcome::Advanced) => {
                self.persisted_shim_seq.fetch_max(seq, Ordering::Release);
                self.last_persisted_shim_seq = seq;
                self.ingest_progress.fetch_add(1, Ordering::Release);
                let spill_dir = self.mgr.spill_dir();
                let prefix = pending_attribution_journal_prefix(&self.ag_id, &self.shim_gen_id);
                let _ = orbit_providers::driver::cleanup_confirmed_attribution_journals(
                    &spill_dir, &prefix, seq,
                );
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
        if let Err(err) = Box::pin(self.mgr.ingest_driver_event_checked_with_shim_source(
            &self.ag_id,
            self.expected_gen,
            event,
            source_seq,
            &self.shim_gen_id,
        ))
        .await
        {
            tracing::warn!(
                agent_id = %self.ag_id,
                %err,
                "Failed to persist {err_label}; freezing shim cursor watermark"
            );
            self.persist_error_latched.store(true, Ordering::Release);
        }
    }
}

struct DriverBootStoreSnapshot {
    extra_dir_strs: Vec<String>,
    profile: Option<orbit_protocol::AgentProfile>,
    persisted_running_bg_tasks: Vec<PersistedBackgroundTask>,
    shim_after_seq: Option<u64>,
    shim_generation_id: String,
    persisted_shim_instance_id: String,
    persisted_active_turn_id: Option<String>,
    persisted_prior_settled_turn_id: Option<String>,
    delivered_pending_dispatches: Vec<(
        orbit_store::StoredPendingPromptDispatch,
        Vec<orbit_store::StoredTurnReplayTailRecord>,
    )>,
    persisted_turn_step_seq: u64,
    persisted_turn_step_seqs: HashMap<String, u64>,
    persisted_historical_open_segments:
        HashMap<String, Vec<orbit_providers::driver::PersistedOpenSegment>>,
    persisted_pending_permissions: Vec<orbit_providers::driver::PersistedPendingPermission>,
    persisted_open_assistant_segments: Vec<orbit_store::StoredOpenStreamingSegment>,
    main_finalized_item_ids: std::collections::HashSet<String>,
    persisted_deferred_prompts: Vec<PersistedDeferredPrompt>,
    persisted_in_flight_prompts: Vec<orbit_providers::driver::UncertainPromptDispatch>,
    persisted_settled_turn_ids: std::collections::HashSet<String>,
    settled_within_confirmed_cursor: std::collections::HashSet<String>,
    acked_reconciled_message_ids: Vec<String>,
    active_replay_checkpoints: Vec<orbit_store::StoredTurnReplayCheckpoint>,
    extra_checkpoint_tails: HashMap<String, Vec<orbit_store::StoredTurnReplayTailRecord>>,
    store_fallback_handoff: Option<String>,
    effective_boot_status: AgentStatus,
    max_settled_shim_seq: u64,
    active_pending_dispatch_turn_ids: std::collections::HashSet<String>,
    healed_phantom_broadcast: Option<(TimelineEvent, AgentSummary)>,
}

struct PreBootReattachAudit {
    attr_spill_dir: PathBuf,
    attr_journal_prefix: String,
    existing_db_gaps: Vec<orbit_store::StoredTurnFrameGap>,
    newly_inserted_gaps: Vec<orbit_store::StoredTurnFrameGap>,
    persisted_attribution_journals: Vec<PathBuf>,
    persisted_attribution_earliest_seq: Option<u64>,
    persisted_attribution_dedup_through_seq: u64,
    stale_covered_journal_paths: Vec<PathBuf>,
    eligible_gap_rebuilds: HashMap<String, GapRebuildTurnState>,
    conflict_blocked_turns: HashMap<String, ConflictTurnFence>,
    required_frame_digests: HashMap<u64, orbit_providers::driver::RequiredFrameDigestCheck>,
    has_current_gen_unrecovered_gap: bool,
}

struct ReattachProbeOutcome {
    shim_reattach_state: orbit_shim::ShimReattachState,
    extra_queried_dispatched: Vec<orbit_shim::DispatchedPromptRecord>,
    reattach_write_statuses: HashMap<String, orbit_shim::ShimWriteStatus>,
    pre_audit: Option<PreBootReattachAudit>,
}

struct HydratedDriverReattach {
    persisted_reattach_state: orbit_providers::driver::ReattachPersistenceContext,
    persisted_open_assistant_segments: Vec<(String, String)>,
    persisted_turn_step_seq: u64,
    replay_shim_after_seq: Option<u64>,
    has_reattach_frame_gap: bool,
    fallback_fresh_shim_generation_id: Option<String>,
}

impl AgentOrchestrator {
    pub(super) fn claude_runtime_dir(&self) -> PathBuf {
        let dir = self.home_dir.join("runtime");
        let abs = if dir.is_absolute() {
            dir
        } else {
            std::env::current_dir()
                .map(|cwd| cwd.join(&dir))
                .unwrap_or(dir)
        };
        crate::platform::canonicalize_clean(&abs)
            .unwrap_or_else(|_| crate::platform::strip_windows_verbatim_prefix(&abs))
    }

    /// Resolve a Unix Domain Socket path guaranteed to fit within platform `sun_path` limits
    /// (104 bytes on Darwin, 108 bytes on Linux), falling back to a verified per-UID `0700` dir.
    pub(super) fn shim_socket_path(&self, kind_prefix: &str, id: &str) -> std::io::Result<PathBuf> {
        use sha2::{Digest, Sha256};
        let mut h = Sha256::new();
        h.update(id.as_bytes());
        let dig = h.finalize();
        let short_id: String = dig[..8].iter().map(|b| format!("{b:02x}")).collect();
        let filename = format!("{kind_prefix}_{short_id}.sock");

        let mut hh = Sha256::new();
        hh.update(self.home_dir.to_string_lossy().as_bytes());
        let hdig = hh.finalize();
        let home_tag: String = hdig[..4].iter().map(|b| format!("{b:02x}")).collect();

        orbit_shim::resolve_private_shim_socket_path(&self.home_dir, &filename, &home_tag)
    }

    pub(super) fn legacy_shim_socket_path(&self, legacy_prefix: &str, id: &str) -> PathBuf {
        self.home_dir
            .join("shims")
            .join(format!("{legacy_prefix}_{id}.sock"))
    }

    /// Awaits asynchronous driver boot readiness (`initialize`, `session/load`, initial config
    /// sync) before starting the prompt delivery acknowledgment clock, preventing false 5s/15s
    /// `send_prompt_failed` timeouts during cold-start/resume handshakes.
    pub(super) async fn wait_for_driver_ready(&self, agent_id: &str) -> anyhow::Result<()> {
        let cur_gen = self.current_generation(agent_id).await;
        let maybe_rx = self
            .slots
            .with_existing_state(agent_id, |st| {
                st.driver_readiness
                    .as_ref()
                    .filter(|(g, _)| *g == cur_gen)
                    .map(|(_, rx)| rx.clone())
            })
            .flatten();
        let Some(mut rx) = maybe_rx else {
            return Ok(());
        };
        let deadline = tokio::time::Instant::now() + DRIVER_BOOT_READY_TIMEOUT;
        loop {
            match &*rx.borrow_and_update() {
                orbit_providers::DriverReadiness::Ready => return Ok(()),
                orbit_providers::DriverReadiness::Failed(reason) => {
                    anyhow::bail!("agent driver failed during startup: {reason}");
                }
                orbit_providers::DriverReadiness::Booting => {}
            }
            match tokio::time::timeout_at(deadline, rx.changed()).await {
                Ok(Ok(())) => continue,
                Ok(Err(_)) => {
                    return match &*rx.borrow() {
                        orbit_providers::DriverReadiness::Ready => Ok(()),
                        orbit_providers::DriverReadiness::Failed(reason) => {
                            anyhow::bail!("agent driver failed during startup: {reason}");
                        }
                        orbit_providers::DriverReadiness::Booting => {
                            anyhow::bail!("agent driver exited before finishing startup");
                        }
                    };
                }
                Err(_) => {
                    anyhow::bail!(
                        "timed out after {}s waiting for agent driver startup to complete",
                        DRIVER_BOOT_READY_TIMEOUT.as_secs()
                    );
                }
            }
        }
    }

    pub(super) fn get_or_resume_driver<'a>(
        self: &'a Arc<Self>,
        agent_id: &'a str,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = anyhow::Result<mpsc::Sender<DriverCommand>>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            if let Some(tx) = self.live_agent_tx(agent_id).await {
                return Ok(tx);
            }

            let start_lock = self.agent_start_lock(agent_id).await;
            let _start_guard = start_lock.lock().await;

            // Re-check after acquiring the per-agent startup lock so concurrent eager-fork startup
            // and user `send_prompt` share the same live shim without socket collision.
            //
            // R13-01 / R14-01: If a naturally exited provider's closed `cmd_tx` still sits in
            // `live_agents`, DO NOT abort `ingest_task` or bump generation while it is still
            // draining `evt_rx`! Wait across poll windows monitoring `ingest_progress`: as long as
            // the old consumer keeps advancing `ingest_progress`, keep waiting until EOF + clean
            // exit. Even if truly stalled with zero progress for the entire patience window, return
            // a retryable error WITHOUT aborting or evicting the draining consumer (preserving
            // every queued event). Only synthetic test entries without an event stream (`evt_tx:
            // None`) use the 50 ms fallback eviction; explicit stops continue to use
            // `stop_and_wait_driver`'s immediate cancellation policy.
            const NATURAL_EXIT_PROGRESS_POLL_WINDOW: std::time::Duration =
                std::time::Duration::from_secs(2);
            const NATURAL_EXIT_MAX_STALLED_WINDOWS: usize = 15;
            const SYNTHETIC_ENTRY_DRAIN_TIMEOUT: std::time::Duration =
                std::time::Duration::from_millis(50);

            let drain_target = {
                let live_guard = self.live_agents.read().await;
                if let Some(entry) = live_guard.get(agent_id) {
                    if !entry.cmd_tx.is_closed() {
                        return Ok(entry.cmd_tx.clone());
                    }
                    Some((
                        entry.generation,
                        Arc::clone(&entry.done_notify),
                        Arc::clone(&entry.ingest_progress),
                        entry.evt_tx.is_some(),
                    ))
                } else {
                    None
                }
            };
            if let Some((stale_gen, done_notify, ingest_progress, has_evt_stream)) = drain_target {
                if has_evt_stream {
                    let mut stalled_windows = 0usize;
                    loop {
                        let notified = done_notify.notified();
                        tokio::pin!(notified);
                        notified.as_mut().enable();
                        let still_present = self
                            .live_agents
                            .read()
                            .await
                            .get(agent_id)
                            .is_some_and(|e| e.generation == stale_gen);
                        if !still_present {
                            break;
                        }
                        let progress_before = ingest_progress.load(Ordering::Acquire);
                        match tokio::time::timeout(NATURAL_EXIT_PROGRESS_POLL_WINDOW, notified)
                            .await
                        {
                            Ok(()) => continue,
                            Err(_) => {
                                let progress_after = ingest_progress.load(Ordering::Acquire);
                                if progress_after != progress_before {
                                    stalled_windows = 0;
                                    continue;
                                }
                                stalled_windows += 1;
                                if stalled_windows >= NATURAL_EXIT_MAX_STALLED_WINDOWS {
                                    anyhow::bail!(
                                        "previous agent session is still draining pending events into storage; please retry shortly"
                                    );
                                }
                            }
                        }
                    }
                } else {
                    let notified = done_notify.notified();
                    tokio::pin!(notified);
                    notified.as_mut().enable();
                    let still_present = self
                        .live_agents
                        .read()
                        .await
                        .get(agent_id)
                        .is_some_and(|e| e.generation == stale_gen);
                    if still_present {
                        let _ = tokio::time::timeout(SYNTHETIC_ENTRY_DRAIN_TIMEOUT, notified).await;
                    }
                    let leftover = {
                        let mut live_guard = self.live_agents.write().await;
                        if live_guard
                            .get(agent_id)
                            .is_some_and(|e| e.generation == stale_gen && e.cmd_tx.is_closed())
                        {
                            live_guard.remove(agent_id)
                        } else {
                            None
                        }
                    };
                    if let Some(stale) = leftover {
                        stale.ingest_abort.abort();
                        self.unfinalized_prompts
                            .write()
                            .await
                            .clear_live_turn(agent_id);
                        self.clear_pending_requests(agent_id).await;
                        self.keep_awake.mark_agent_idle(agent_id);
                        stale.done_notify.notify_waiters();
                    }
                }
            }

            let aid = agent_id.to_string();
            let (summary, resume_ref) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let summary = s
                        .get_agent(&aid)?
                        .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))?;
                    let resume_ref = s.get_persistence_ref(&aid)?;
                    Ok((summary, resume_ref))
                })
                .await?;
            let (executable, _) = self
                .resolve_launch_executable(summary.provider, summary.acp_agent_id.as_deref())
                .await?;
            // R18-01: If a surviving shim is STILL ALIVE on disk (e.g. a previous cold reattach
            // deferred because the shim was `AliveButBusy`), reattach to it preserving its PID and
            // `shim_cursor_generation` instead of resetting generation and killing the live process!
            let surviving_alive = match self.shim_socket_path("a", agent_id).ok() {
                Some(ref sock) if sock.exists() || orbit_shim::pid_file_path(sock).exists() => {
                    probe_existing_shim(sock).await || orbit_shim::is_recorded_shim_alive(sock)
                }
                _ => false,
            };
            let launch_gen = self.bump_generation(agent_id).await;

            Box::pin(self.spawn_and_wire_driver_locked(
                &summary,
                executable,
                resume_ref,
                None,
                false,
                None,
                surviving_alive,
                launch_gen,
            ))
            .await
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn spawn_and_wire_driver(
        self: &Arc<Self>,
        summary: &AgentSummary,
        executable: PathBuf,
        resume_session_id: Option<String>,
        fork_from_session_id: Option<String>,
        native_fork_only: bool,
        explicit_handoff_context: Option<String>,
        reattach_existing_shim: bool,
        expected_gen: u64,
    ) -> anyhow::Result<mpsc::Sender<DriverCommand>> {
        let res = {
            let start_lock = self.agent_start_lock(&summary.agent_id).await;
            let _start_guard = start_lock.lock().await;
            if self.current_generation(&summary.agent_id).await != expected_gen {
                anyhow::bail!("agent session was reset before startup");
            }
            Box::pin(self.spawn_and_wire_driver_locked(
                summary,
                executable,
                resume_session_id,
                fork_from_session_id,
                native_fork_only,
                explicit_handoff_context,
                reattach_existing_shim,
                expected_gen,
            ))
            .await
        };
        if res.is_ok() {
            let orch = Arc::clone(self);
            let aid = summary.agent_id.clone();
            tokio::spawn(async move {
                orch.replay_plan_approval_journals(Some(&aid)).await;
            });
        }
        res
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn spawn_and_wire_driver_locked(
        self: &Arc<Self>,
        summary: &AgentSummary,
        executable: PathBuf,
        resume_session_id: Option<String>,
        fork_from_session_id: Option<String>,
        native_fork_only: bool,
        explicit_handoff_context: Option<String>,
        reattach_existing_shim: bool,
        expected_gen: u64,
    ) -> anyhow::Result<mpsc::Sender<DriverCommand>> {
        let primary_sock = self.shim_socket_path("a", &summary.agent_id)?;
        let legacy_sock = self.legacy_shim_socket_path("agent", &summary.agent_id);
        let shim_socket =
            if reattach_existing_shim && !primary_sock.exists() && legacy_sock.exists() {
                legacy_sock
            } else {
                primary_sock
            };

        if !reattach_existing_shim && resume_session_id.is_none() {
            self.slots.with_existing_state_mut(&summary.agent_id, |st| {
                st.roster_state = None;
                st.injected_rule_hashes.clear();
            });
        }

        let aid_boot = summary.agent_id.clone();
        let profile_id_boot = summary.profile_id.clone();
        let latest_seq_boot = summary.latest_seq;
        let status_boot = summary.status.clone();
        let generated_shim_gen_id = format!("sgen_{}", Uuid::new_v4().simple());
        let generated_shim_gen_boot = generated_shim_gen_id.clone();
        let need_fallback_handoff = explicit_handoff_context.is_none()
            && !reattach_existing_shim
            && (resume_session_id.is_some()
                || fork_from_session_id.is_some()
                || latest_seq_boot > 0);
        // R21-01 / R21-04 / R39-04: Flush any peer-delivered permission journal AND peer-confirmed
        // control settlement handoff log for this agent BEFORE loading boot state, and clear stale
        // per-turn persist-failure latches from any previous driver generation.
        self.flush_permission_delivery_journal(Some(&summary.agent_id))
            .await;
        self.flush_control_settlement_handoff(Some(&summary.agent_id))
            .await;
        if !reattach_existing_shim {
            self.finalize_dead_agent_control_ops(
                &summary.agent_id,
                None,
                "shim/process exited before control response was received",
            )
            .await;
        }
        self.slots.with_existing_state_mut(&summary.agent_id, |st| {
            st.failed_persist_turns.clear();
            st.gap_incomplete_turns.clear();
            st.gap_rebuild_staging.clear();
            st.conflict_blocked_turns.clear();
        });

        // Phase 1: Probe surviving shim socket, inspect write ledger, and run Pass-1 attribution
        // journal validation + atomic gap persistence before mutating any pending dispatch state.
        let probe = self
            .probe_or_reattach_shim(
                summary,
                &shim_socket,
                reattach_existing_shim,
                &generated_shim_gen_id,
            )
            .await?;

        // Phase 2: Load & reconcile authoritative SQLite boot snapshot under `try_store`.
        let boot = self
            .load_driver_boot_store_snapshot(
                aid_boot,
                profile_id_boot,
                latest_seq_boot,
                status_boot,
                generated_shim_gen_boot,
                need_fallback_handoff,
                reattach_existing_shim,
                &probe.shim_reattach_state,
                &probe.extra_queried_dispatched,
                probe.reattach_write_statuses,
            )
            .await?;

        let DriverBootStoreSnapshot {
            extra_dir_strs,
            profile,
            persisted_running_bg_tasks,
            shim_after_seq: confirmed_shim_after_seq,
            shim_generation_id,
            persisted_shim_instance_id,
            persisted_active_turn_id,
            persisted_prior_settled_turn_id,
            delivered_pending_dispatches,
            persisted_turn_step_seq,
            persisted_turn_step_seqs,
            persisted_historical_open_segments,
            persisted_pending_permissions,
            persisted_open_assistant_segments: raw_open_segments,
            main_finalized_item_ids,
            persisted_deferred_prompts,
            persisted_in_flight_prompts,
            persisted_settled_turn_ids,
            settled_within_confirmed_cursor,
            acked_reconciled_message_ids,
            active_replay_checkpoints,
            extra_checkpoint_tails,
            store_fallback_handoff,
            effective_boot_status,
            max_settled_shim_seq,
            active_pending_dispatch_turn_ids,
            healed_phantom_broadcast,
        } = *boot;
        if let Some((healed_ev, mut healed_ag)) = healed_phantom_broadcast {
            let (pending, waiting_on) = self.cached_async_work_snapshot(&healed_ag);
            healed_ag.has_pending_async_work = pending;
            healed_ag.waiting_on = waiting_on;
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(healed_ev));
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(healed_ag));
        }

        // Phase 3: Merge 3-source open streaming segments, guard ring-evicted ambiguity, hydrate
        // gap rebuild staging & conflict fences, and assemble `ReattachPersistenceContext`.
        let HydratedDriverReattach {
            persisted_reattach_state,
            persisted_open_assistant_segments,
            persisted_turn_step_seq,
            replay_shim_after_seq,
            has_reattach_frame_gap,
            fallback_fresh_shim_generation_id,
        } = self
            .hydrate_driver_reattach_state(
                summary,
                &shim_socket,
                reattach_existing_shim,
                confirmed_shim_after_seq,
                &shim_generation_id,
                persisted_active_turn_id.as_deref(),
                &delivered_pending_dispatches,
                persisted_turn_step_seq,
                persisted_turn_step_seqs,
                persisted_historical_open_segments,
                persisted_pending_permissions,
                raw_open_segments,
                &main_finalized_item_ids,
                persisted_in_flight_prompts,
                settled_within_confirmed_cursor,
                acked_reconciled_message_ids,
                &active_replay_checkpoints,
                &extra_checkpoint_tails,
                &effective_boot_status,
                max_settled_shim_seq,
                active_pending_dispatch_turn_ids,
                probe.shim_reattach_state,
                probe.extra_queried_dispatched,
                probe.pre_audit,
            )
            .await?;

        let mut extra_dirs: Vec<PathBuf> = extra_dir_strs
            .into_iter()
            .map(|s| crate::expand_host_path(&s))
            .collect();

        let attachments_dir = self.home_dir.join("attachments");
        let _ = tokio::fs::create_dir_all(&attachments_dir).await;
        if !extra_dirs.contains(&attachments_dir) {
            extra_dirs.push(attachments_dir.clone());
        }

        let orch_cfg = self.orch_config.read().await.clone();
        let mcp_enabled = orch_cfg.mcp_inject_enabled
            && profile
                .as_ref()
                .map(|p| p.mcp_policy.enabled)
                .unwrap_or(true);
        let daemon_port = *self.listen_port.read().await;

        let mcp_spec = if mcp_enabled && daemon_port > 0 {
            Some(OrbitMcpLaunchSpec {
                server_name: "orbit".to_string(),
                http_url: format!(
                    "http://127.0.0.1:{daemon_port}/mcp/agents?caller_agent_id={}",
                    summary.agent_id
                ),
                bearer_token: crate::mcp::issue_agent_mcp_token(&self.mcp_token, &summary.agent_id),
                stdio_command: self.effective_orbit_exe(),
                stdio_args: vec![
                    "--home".into(),
                    self.home_dir.to_string_lossy().to_string(),
                    "mcp".into(),
                    "--caller-agent-id".into(),
                    summary.agent_id.clone(),
                ],
            })
        } else {
            None
        };

        let mut extra_env = HashMap::new();
        extra_env.insert("ORBIT_AGENT_ID".into(), summary.agent_id.clone());
        extra_env.insert("ORBIT_WORKSPACE_ID".into(), summary.workspace_id.clone());
        extra_env.insert("ORBIT_HOST_ID".into(), self.host_id.clone());
        if let Some(ref parent_id) = summary.parent_agent_id {
            extra_env.insert("ORBIT_PARENT_AGENT_ID".into(), parent_id.clone());
        }
        if let Some(ref parent_host) = summary.parent_host_id {
            extra_env.insert("ORBIT_PARENT_HOST_ID".into(), parent_host.clone());
        }
        extra_env.insert(
            "ORBIT_HOME".into(),
            self.home_dir.to_string_lossy().to_string(),
        );
        if daemon_port > 0 {
            extra_env.insert(
                "ORBIT_SERVER".into(),
                format!("ws://127.0.0.1:{daemon_port}/ws"),
            );
        }
        #[cfg(windows)]
        let mut isolated = summary
            .account_slot_id()
            .is_some_and(|s| s != orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID);
        let mut started_account_principal_hash: Option<String> = None;
        if let Some(mgr) = self.account_slots().await {
            let effective_slot = summary
                .account_slot_id()
                .map(ToOwned::to_owned)
                .or(mgr.default_slot_for(summary.provider).await);
            let is_default_slot = effective_slot
                .as_deref()
                .is_none_or(|s| s == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID);
            #[cfg(windows)]
            {
                isolated = !is_default_slot;
            }
            if is_default_slot {
                if let Some((_, hash)) = mgr.detected_default_identity(summary.provider).await {
                    started_account_principal_hash = hash;
                }
            } else if let Some(ref sid) = effective_slot {
                let slot_env = mgr.slot_env_for(summary.provider, sid).await;
                extra_env.extend(slot_env);
            }
        }
        #[cfg(windows)]
        orbit_providers::readiness::authorize_session_env(
            summary.provider,
            summary.model.as_deref(),
            isolated,
            &mut extra_env,
            |key| std::env::var(key).ok(),
        );
        if matches!(summary.provider, ProviderKind::ClaudeCode) && daemon_port > 0 {
            extra_env.insert("ORBIT_PRE_TOOL_HOOK".into(), "1".into());
        } else if matches!(summary.provider, ProviderKind::Codex) {
            let cwd_path = PathBuf::from(&summary.cwd);
            let cwd_rules = summary.cwd.clone();
            let has_deny_rule = self
                .try_store(move |s| s.list_permission_rules(Some(&cwd_rules)))
                .await
                .ok()
                .is_some_and(|rules| {
                    rules
                        .iter()
                        .any(|r| matches!(r.decision, orbit_protocol::PermissionRuleDecision::Deny))
                });
            let has_pre_hook = self
                .hooks
                .list_snapshot(Some(&cwd_path))
                .await
                .ok()
                .is_some_and(|snap| {
                    snap.hooks
                        .iter()
                        .any(|h| h.enabled && h.event == orbit_protocol::HookEventKind::PreToolUse)
                });
            if has_deny_rule || has_pre_hook {
                extra_env.insert("ORBIT_STRICT_TOOL_GATING".into(), "1".into());
            }
        }

        let persisted_bg_wait = effective_boot_status.is_waiting();
        let persisted_initializing = matches!(&effective_boot_status, AgentStatus::Initializing);

        let initial_confirmed_shim_seq = confirmed_shim_after_seq
            .filter(|&seq| seq < u64::MAX)
            .unwrap_or(0);
        let initial_replay_shim_seq = replay_shim_after_seq
            .filter(|&seq| seq < u64::MAX)
            .unwrap_or(0);
        // Provider-side tracker passed to `SessionLaunchConfig` (only used internally by the
        // provider during boot/handshake). Daemon cursor persistence NEVER reads this directly
        // (R13-02); instead, `ingest_task` advances the separate consumer-owned
        // `persisted_shim_seq` strictly after ordered `DriverEvent::ShimFrameBoundary` barriers
        // pass through `evt_rx` and all derived events are durably persisted.
        let provider_shim_seq_tracker = Arc::new(AtomicU64::new(initial_replay_shim_seq));
        let persisted_shim_seq = Arc::new(AtomicU64::new(initial_confirmed_shim_seq));
        let deferred_shim_seq = Arc::new(AtomicU64::new(0));
        let persist_error_latched =
            Arc::new(std::sync::atomic::AtomicBool::new(has_reattach_frame_gap));
        let control_settlement_fence = Arc::new(ControlSettlementFence::new());
        let ingest_progress = Arc::new(AtomicU64::new(0));
        let fallback_handoff_context = explicit_handoff_context.or(store_fallback_handoff);

        let acp_spec = if summary.provider == ProviderKind::Acp {
            summary
                .acp_agent_id
                .as_deref()
                .and_then(|id| orbit_providers::get_acp_agent_spec(&self.home_dir, id))
        } else {
            None
        };

        let boundary = crate::sandbox::Boundary::for_shim(
            &self.home_dir,
            Some(&summary.agent_id),
            !matches!(
                summary.provider,
                ProviderKind::ClaudeCode
                    | ProviderKind::Codex
                    | ProviderKind::Antigravity
                    | ProviderKind::Pi
            ),
        )
        .await?;
        let mut effective_system_prompt = profile.and_then(|p| p.system_prompt_append);
        if summary.is_personal_router()
            && let Some(router) = self.personal_router().await
        {
            let router_prompt = router.router_system_prompt_for_launch().await;
            effective_system_prompt = Some(match effective_system_prompt {
                Some(existing) if !existing.trim().is_empty() => {
                    format!("{router_prompt}\n\n{}", existing.trim())
                }
                _ => router_prompt,
            });
        }
        let persisted_active_turn_id_for_hydrate = persisted_active_turn_id.clone();
        let handle = Box::pin(spawn_provider_session(SessionLaunchConfig {
            sandbox: boundary.policy.clone(),
            egress_proxy_url: boundary.url(),
            agent_id: summary.agent_id.clone(),
            provider: summary.provider,
            executable,
            orbit_exe: self.effective_orbit_exe(),
            shim_socket,
            runtime_dir: self.claude_runtime_dir(),
            cwd: PathBuf::from(&summary.cwd),
            extra_dirs,
            attachments_dir: Some(attachments_dir),
            model: summary.model.clone(),
            effort: summary.effort,
            fast_mode: summary.fast_mode,
            mode: summary.mode.clone(),
            resume_session_id,
            fork_from_session_id,
            native_fork_only,
            mcp_spec,
            system_prompt_append: effective_system_prompt,
            extra_env,
            reattach_existing_shim,
            shim_after_seq: replay_shim_after_seq,
            shim_seq_tracker: provider_shim_seq_tracker,
            persisted_active_turn_id,
            persisted_turn_step_seq,
            persisted_open_assistant_segments,
            persisted_deferred_prompts,
            persisted_settled_turn_ids,
            persisted_reattach_state,
            fallback_handoff_context,
            persisted_running_bg_tasks,
            persisted_bg_wait,
            persisted_initializing,
            acp_agent_id: summary.acp_agent_id.clone(),
            acp_spec,
        }))
        .await
        .map_err(|e| anyhow::anyhow!(e))?;

        if self.current_generation(&summary.agent_id).await != expected_gen {
            let _ = handle.cmd_tx.send(DriverCommand::Shutdown).await;
            anyhow::bail!("agent session was reset during startup");
        }

        // R27-03: Bind the live agent strictly to the ACTUAL physical shim instance! Whenever
        // `reattach_existing_shim == true` fell back inside the provider (`acp_generic.rs:164`
        // etc.) to spawning a FRESH shim (`!handle.reattached_existing_shim`), OR the reattached
        // physical `shim_instance_id` differs from the recorded instance, IMMEDIATELY mint a
        // brand-new `shim_generation_id` and reset the SQLite shim generation BEFORE registering
        // `LiveAgentEntry` so the fresh shim's empty ledger can NEVER cancel an older shim's
        // `'prepared'` intent!
        let actual_shim_instance_id = handle.shim_instance_id.clone().unwrap_or_default();
        let physical_instance_changed = !handle.reattached_existing_shim
            || (!persisted_shim_instance_id.trim().is_empty()
                && !actual_shim_instance_id.trim().is_empty()
                && persisted_shim_instance_id.trim() != actual_shim_instance_id.trim());
        let effective_shim_generation_id = if reattach_existing_shim && physical_instance_changed {
            let new_gen = fallback_fresh_shim_generation_id
                .unwrap_or_else(|| format!("sgen_{}", Uuid::new_v4().simple()));
            let aid_rst = summary.agent_id.clone();
            let new_gen_db = new_gen.clone();
            let inst_db = actual_shim_instance_id.clone();
            self.finalize_dead_agent_control_ops(
                &summary.agent_id,
                Some((&new_gen, &actual_shim_instance_id)),
                "shim/process exited before control response was received",
            )
            .await;
            self.try_store(move |s| {
                s.reset_agent_shim_generation_with_instance(&aid_rst, &new_gen_db, &inst_db)
            })
            .await?;
            persisted_shim_seq.store(0, Ordering::Release);
            new_gen
        } else {
            if !actual_shim_instance_id.trim().is_empty() {
                let aid_inst = summary.agent_id.clone();
                let sgen_inst = shim_generation_id.clone();
                let inst_db = actual_shim_instance_id.clone();
                let _ = self
                    .try_store(move |s| {
                        s.set_agent_shim_instance_id_for_generation(&aid_inst, &sgen_inst, &inst_db)
                    })
                    .await;
            }
            shim_generation_id
        };

        // R14-02 / R15-03: Hydrate active turn attribution and ALL delivered-but-unfinalized spill
        // buffers into `unfinalized_prompts` BEFORE spawning `ingest_task`, without allowing an
        // older unfinalized turn A to overwrite a newer active turn B.
        if reattach_existing_shim
            && handle.reattached_existing_shim
            && !physical_instance_changed
            && (persisted_active_turn_id_for_hydrate.is_some()
                || persisted_prior_settled_turn_id.is_some()
                || !delivered_pending_dispatches.is_empty())
        {
            let spill_dir = self.spill_dir();
            self.unfinalized_prompts
                .write()
                .await
                .hydrate_reattached_turn(
                    &summary.agent_id,
                    persisted_active_turn_id_for_hydrate.as_deref(),
                    persisted_prior_settled_turn_id.as_deref(),
                    &delivered_pending_dispatches,
                    &spill_dir,
                );
        }

        let cmd_tx = handle.cmd_tx.clone();
        let evt_tx_live = handle.evt_tx.clone();
        let ready_rx = handle.ready_rx;
        let done_notify = Arc::new(tokio::sync::Notify::new());

        // Phase 4: Spawn the unified per-generation ingest & shim-cursor supervisor task.
        let ingest_ctx = IngestLoopCtx {
            mgr: Arc::clone(self),
            ag_id: summary.agent_id.clone(),
            expected_gen,
            shim_gen_id: effective_shim_generation_id.clone(),
            persist_error_latched: Arc::clone(&persist_error_latched),
            control_settlement_fence: Arc::clone(&control_settlement_fence),
            last_persisted_shim_seq: persisted_shim_seq.load(Ordering::Acquire),
            persisted_shim_seq: Arc::clone(&persisted_shim_seq),
            deferred_shim_seq: Arc::clone(&deferred_shim_seq),
            ingest_progress: Arc::clone(&ingest_progress),
        };
        let ingest_task = Self::spawn_ingest_loop(
            ingest_ctx,
            handle.evt_rx,
            boundary,
            Arc::clone(&done_notify),
        );

        {
            let mut live_guard = self.live_agents.write().await;
            if self.current_generation(&summary.agent_id).await != expected_gen {
                drop(live_guard);
                ingest_task.abort();
                let _ = cmd_tx.send(DriverCommand::Shutdown).await;
                anyhow::bail!("agent session was reset during startup");
            }
            self.slots.with_state_mut(&summary.agent_id, |st| {
                if !actual_shim_instance_id.trim().is_empty() {
                    st.live_shim_instance = Some((expected_gen, actual_shim_instance_id));
                }
                st.driver_readiness = ready_rx.map(|rx| (expected_gen, rx));
                st.started_account_principal_hash = started_account_principal_hash;
            });
            live_guard.insert(
                summary.agent_id.clone(),
                LiveAgentEntry {
                    generation: expected_gen,
                    shim_generation_id: effective_shim_generation_id,
                    cmd_tx: cmd_tx.clone(),
                    evt_tx: Some(evt_tx_live),
                    done_notify,
                    ingest_abort: ingest_task.abort_handle(),
                    persisted_shim_seq,
                    deferred_shim_seq,
                    persist_error_latched,
                    control_settlement_fence,
                    ingest_progress,
                },
            );
        }

        Ok(cmd_tx)
    }

    async fn probe_or_reattach_shim(
        &self,
        summary: &AgentSummary,
        shim_socket: &Path,
        reattach_existing_shim: bool,
        generated_shim_gen_id: &str,
    ) -> anyhow::Result<ReattachProbeOutcome> {
        // R16-01 / R16-03 / R17-01 / R18-02 / R18-05 / R19-04: Probe the surviving shim's
        // authoritative `AttachAck` state whenever cold reattach has `driver_deferred_prompts`,
        // unverified `'prepared'` rows, delivered-unfinalized rows, or an already-persisted shim
        // cursor (`existing_cursor.is_some()`), skipping the extra handshake on fresh first-time
        // binds (preserving compatibility with single-accept test shims).
        struct ReconcileProbeKeys {
            need_probe: bool,
            unverified_mids: Vec<String>,
            deferred_mids: Vec<String>,
            delivered_mids: Vec<String>,
        }
        let probe_keys = if reattach_existing_shim {
            let aid_probe = summary.agent_id.clone();
            self.try_store(move |s| -> anyhow::Result<ReconcileProbeKeys> {
                let deferred_mids: Vec<String> = s
                    .list_driver_deferred_prompts(&aid_probe)
                    .unwrap_or_default()
                    .into_iter()
                    .map(|d| d.message_id)
                    .filter(|m| !m.trim().is_empty())
                    .collect();
                let unverified_mids: Vec<String> = s
                    .list_unverified_pending_prompt_dispatches(&aid_probe)
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|u| !u.shim_generation_id.trim().is_empty())
                    .map(|u| u.message_id)
                    .filter(|m| !m.trim().is_empty())
                    .collect();
                let delivered_mids: Vec<String> = s
                    .list_delivered_pending_prompt_dispatches(&aid_probe)
                    .unwrap_or_default()
                    .into_iter()
                    .map(|d| d.message_id)
                    .filter(|m| !m.trim().is_empty())
                    .collect();
                let has_cursor = s.get_agent_shim_cursor(&aid_probe).is_some();
                let need_probe = !deferred_mids.is_empty()
                    || !unverified_mids.is_empty()
                    || !delivered_mids.is_empty()
                    || has_cursor;
                Ok(ReconcileProbeKeys {
                    need_probe,
                    unverified_mids,
                    deferred_mids,
                    delivered_mids,
                })
            })
            .await
            .unwrap_or(ReconcileProbeKeys {
                need_probe: false,
                unverified_mids: Vec::new(),
                deferred_mids: Vec::new(),
                delivered_mids: Vec::new(),
            })
        } else {
            ReconcileProbeKeys {
                need_probe: false,
                unverified_mids: Vec::new(),
                deferred_mids: Vec::new(),
                delivered_mids: Vec::new(),
            }
        };
        let shim_reattach_state = if probe_keys.need_probe {
            orbit_shim::ShimClient::query_reattach_state(shim_socket)
                .await
                .unwrap_or_default()
        } else {
            orbit_shim::ShimReattachState::default()
        };
        // R18-05 / R19-04: When the 4,096 `AttachAck` snapshot truncated, query the surviving shim
        // directly for ALL stable keys in BOTH `pending_prompt_dispatches` (unverified `'prepared'`
        // + delivered) AND `driver_deferred_prompts` that are missing from the 4,096 snapshot so
        // unacknowledged records retained beyond 4,096 still reconcile exact-once AND resume their
        // original in-flight execution in `ReattachReplayRouter`!
        let extra_queried_dispatched =
            if shim_reattach_state.prompt_tracking && shim_reattach_state.tracking_truncated {
                let mut seen_missing = std::collections::HashSet::new();
                let missing_ids: Vec<String> = probe_keys
                    .unverified_mids
                    .iter()
                    .chain(probe_keys.deferred_mids.iter())
                    .chain(probe_keys.delivered_mids.iter())
                    .filter(|mid| {
                        !shim_reattach_state
                            .dispatched_prompts
                            .iter()
                            .any(|r| r.message_id == **mid)
                            && seen_missing.insert((*mid).clone())
                    })
                    .cloned()
                    .collect();
                if !missing_ids.is_empty()
                    && let Ok(qstate) =
                        orbit_shim::ShimClient::query_dispatched_prompts(shim_socket, &missing_ids)
                            .await
                    && qstate.prompt_tracking
                {
                    qstate.dispatched_prompts
                } else {
                    Vec::new()
                }
            } else {
                Vec::new()
            };
        if reattach_existing_shim && shim_reattach_state.write_idempotency_supported {
            self.reconcile_pending_permissions_against_shim(&summary.agent_id, shim_socket)
                .await;
        }
        // R24-01 / R24-02: Query the surviving shim's non-blocking `WriteIdempotencyLedger` for
        // all unverified `'prepared'` rows BEFORE reconciling them on cold reattach so an
        // `InFlight` prompt is NEVER falsely cancelled by `dispatched_prompts` absence and is
        // rehydrated into the driver's `UncertainPromptTracker` before deferred prompts drain.
        let reattach_write_statuses: HashMap<String, orbit_shim::ShimWriteStatus> =
            if reattach_existing_shim
                && shim_reattach_state.write_idempotency_supported
                && !probe_keys.unverified_mids.is_empty()
                && let Ok(wres) = orbit_shim::ShimClient::query_write_status(
                    shim_socket,
                    &probe_keys.unverified_mids,
                )
                .await
                && wres.supported
            {
                wres.entries
                    .into_iter()
                    .map(|e| (e.idempotency_key, e.status))
                    .collect()
            } else {
                HashMap::new()
            };
        // R28-01 / R28-02 / R28-04 / R29-01 / R29-02 / R29-03 / R29-04 / R29-06:
        // Perform Pass-1 journal + live-ring verification AND atomic `unrecovered_turn_frame_gaps`
        // persistence BEFORE mutating `pending_prompt_dispatches`, calling `AckDispatched`,
        // emitting notices, or spawning the provider! If persisting a newly detected gap fails in
        // SQLite (`R29-02`), propagate `Err` immediately while leaving all recovery state intact.
        let attr_spill_dir_pre = self.spill_dir();
        let _ = orbit_shim::ensure_private_dir(&attr_spill_dir_pre);
        let pre_audit = if reattach_existing_shim {
            let aid_pre = summary.agent_id.clone();
            let status_pre = summary.status.clone();
            let gen_fallback_pre = generated_shim_gen_id.to_string();
            let ring_earliest = shim_reattach_state.earliest_buffered_seq;
            let ring_latest = shim_reattach_state.latest_seq.unwrap_or(ring_earliest);
            let live_inst_pre = shim_reattach_state
                .shim_instance_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            let extra_dispatched_pre = extra_queried_dispatched.clone();
            let shim_dispatched_pre = shim_reattach_state.dispatched_prompts.clone();
            let (
                pre_cursor_opt,
                pre_shim_gen,
                pre_persisted_inst,
                pre_existing_db_gaps,
                pre_settled_turn_ids,
                pre_open_segs_by_turn,
                pre_pending_inst_opt,
                pre_active_tid_hint,
            ) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let (cur_opt, eff_gen) =
                        s.ensure_agent_shim_generation(&aid_pre, &gen_fallback_pre)?;
                    let persisted_inst = s.get_agent_shim_instance_id(&aid_pre);
                    let existing_gaps = s.list_unrecovered_turn_frame_gaps(&aid_pre)?;
                    let settled_ids = s.try_list_settled_turn_ids(&aid_pre)?;
                    let open_by_turn =
                        s.list_open_streaming_assistant_segments_by_turn(&aid_pre, &eff_gen);
                    let delivered = s
                        .list_delivered_pending_prompt_dispatches(&aid_pre)
                        .unwrap_or_default();
                    let unverified = s
                        .list_unverified_pending_prompt_dispatches(&aid_pre)
                        .unwrap_or_default();
                    let pending_inst = delivered
                        .iter()
                        .chain(unverified.iter())
                        .map(|d| d.shim_instance_id.trim())
                        .find(|inst| !inst.is_empty())
                        .map(ToOwned::to_owned);
                    let confirmed_cur_pre = cur_opt.filter(|&c| c < u64::MAX).unwrap_or(0);
                    let future_tids: std::collections::HashSet<String> = extra_dispatched_pre
                        .iter()
                        .chain(shim_dispatched_pre.iter())
                        .filter(|r| r.dispatched_after_seq > confirmed_cur_pre)
                        .filter_map(|r| r.turn_id.as_deref())
                        .map(str::trim)
                        .filter(|t| !t.is_empty())
                        .map(ToOwned::to_owned)
                        .collect();
                    let active_hint = s
                        .infer_reattach_active_turn_id_excluding(
                            &aid_pre,
                            &status_pre,
                            &future_tids,
                        )
                        .or_else(|| unverified.last().map(|u| u.turn_id.clone()));
                    Ok((
                        cur_opt,
                        eff_gen,
                        persisted_inst,
                        existing_gaps,
                        settled_ids,
                        open_by_turn,
                        pending_inst,
                        active_hint,
                    ))
                })
                .await?;

            let confirmed_cur = pre_cursor_opt.filter(|&c| c < u64::MAX).unwrap_or(0);
            let skip_replay_tail = pre_cursor_opt.is_none() && summary.latest_seq > 0;
            let persisted_inst_opt = Some(pre_persisted_inst.trim()).filter(|s| !s.is_empty());
            let expected_inst_opt = live_inst_pre
                .as_deref()
                .or(persisted_inst_opt)
                .or(pre_pending_inst_opt.as_deref());
            let attr_journal_prefix =
                pending_attribution_journal_prefix(&summary.agent_id, &pre_shim_gen);

            let mut candidate_journals = Vec::new();
            let mut stale_covered_journal_paths = Vec::new();
            let mut conflict_err: Option<orbit_providers::driver::ReattachMergeError> = None;
            for j in orbit_providers::driver::list_attribution_journals(
                &attr_spill_dir_pre,
                &attr_journal_prefix,
            ) {
                if j.header.agent_id != summary.agent_id
                    || j.header.shim_generation_id != pre_shim_gen
                {
                    continue;
                }
                let j_inst = j
                    .header
                    .shim_instance_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                if let Some(expected_inst) = expected_inst_opt {
                    if j_inst != Some(expected_inst) {
                        continue;
                    }
                } else if j_inst.is_some() {
                    continue;
                }
                if j.max_seq.is_some_and(|ms| ms <= confirmed_cur) {
                    stale_covered_journal_paths.push(j.path);
                    continue;
                }
                if j.has_conflict {
                    let c_seq = j
                        .conflict_seq
                        .unwrap_or_else(|| confirmed_cur.saturating_add(1));
                    let j_sha = j.conflict_digests.first().cloned().unwrap_or_default();
                    let alt_sha = j.conflict_digests.get(1).cloned().unwrap_or_default();
                    conflict_err = Some(orbit_providers::driver::ReattachMergeError::Conflict {
                        conflict_seq: c_seq,
                        journal_sha256: j_sha,
                        live_sha256: alt_sha,
                        live_is_authoritative: false,
                        detail: format!(
                            "conflicting frames at seq {c_seq} in attribution journal {}",
                            j.path.display()
                        ),
                    });
                    continue;
                }
                if j.max_seq.is_some_and(|ms| ms > confirmed_cur) {
                    candidate_journals.push(j);
                }
            }

            // R30-01: Collect the bounded set of conflict sequence numbers from persisted
            // same-instance conflict gaps so Pass-1 streaming validation captures their observed
            // digests and verifies them even after the conflict frame has naturally exited the
            // surviving shim's 256-frame live ring!
            let digest_probe_seqs: std::collections::HashSet<u64> = pre_existing_db_gaps
                .iter()
                .filter(|g| {
                    g.is_conflict_gap()
                        && g.shim_generation_id == pre_shim_gen
                        && expected_inst_opt.is_some_and(|exp| g.shim_instance_id.trim() == exp)
                })
                .map(|g| g.gap_start_seq)
                .collect();

            let candidate_paths: Vec<PathBuf> =
                candidate_journals.iter().map(|j| j.path.clone()).collect();
            let mut journal_covered_intervals: Vec<(u64, u64)> = Vec::new();
            let mut persisted_attribution_journals: Vec<PathBuf> = Vec::new();
            let mut persisted_attribution_earliest_seq: Option<u64> = None;
            let mut persisted_attribution_dedup_through_seq: u64 = 0;
            let mut observed_journal_digests: HashMap<u64, String> = HashMap::new();
            let mut ring_digests: HashMap<u64, [u8; 32]> = HashMap::new();
            let mut peeked_ring_frames: Vec<orbit_shim::ShimFrame> = Vec::new();

            let overlaps_live_ring = ring_earliest > 0
                && ring_latest >= ring_earliest
                && candidate_journals
                    .iter()
                    .any(|j| j.max_seq.is_some_and(|ms| ms >= ring_earliest));
            let has_legacy_missing_open_snapshot = pre_existing_db_gaps
                .iter()
                .any(|g| g.confirmed_open_segment.is_legacy_missing());
            let need_ring_peek = overlaps_live_ring
                || ((!digest_probe_seqs.is_empty() || has_legacy_missing_open_snapshot)
                    && ring_earliest > 0);
            if need_ring_peek
                && let Ok((_, peeked_frames)) =
                    orbit_shim::ShimClient::peek_buffered_shim_frames(shim_socket).await
            {
                for f in &peeked_frames {
                    if let Some(fseq) = f.seq() {
                        ring_digests.insert(fseq, orbit_providers::driver::shim_frame_sha256(f));
                    }
                }
                peeked_ring_frames = peeked_frames;
            }

            if conflict_err.is_none() && !candidate_paths.is_empty() {
                // R29-01 / R29-03 / R30-01: Whenever any candidate journal overlaps the surviving
                // shim's live <= 256-frame ring OR persisted conflict digests exist, verify every
                // overlapping frame and capture probed conflict digests BEFORE booting the
                // provider or trusting the journal!
                let scan_paths = candidate_paths.clone();
                let ring_digests_scan = ring_digests.clone();
                let probe_seqs_scan = digest_probe_seqs.clone();
                match tokio::task::spawn_blocking(move || {
                    orbit_providers::driver::validate_attribution_journals_streaming_with_ring(
                        &scan_paths,
                        confirmed_cur,
                        &ring_digests_scan,
                        &probe_seqs_scan,
                    )
                })
                .await
                {
                    Ok(Ok(val)) => {
                        if let Some(min_s) = val.min_seq {
                            persisted_attribution_earliest_seq =
                                Some(min_s.max(confirmed_cur.saturating_add(1)));
                        }
                        if let Some(max_s) = val.max_seq {
                            persisted_attribution_dedup_through_seq = max_s;
                        }
                        journal_covered_intervals = val.covered_intervals;
                        observed_journal_digests = val.observed_digests;
                        persisted_attribution_journals = candidate_paths;
                    }
                    Ok(Err(merge_err)) => {
                        conflict_err = Some(merge_err);
                    }
                    Err(join_err) => {
                        conflict_err =
                            Some(orbit_providers::driver::ReattachMergeError::Integrity {
                                seq: None,
                                detail: format!("journal validation task failed: {join_err}"),
                            });
                    }
                }
            }

            // R30-01: Even when the conflicting frame has naturally exited the surviving shim's
            // live ring (e.g. after 48 follow-up turns), enforce every persisted same-instance
            // conflict digest constraint BEFORE trusting any candidate journal! An unmodified
            // corrupt/disputed journal MUST be rejected and quarantined, preserving the gap row,
            // recovery journal, and open/unfinalized turn state.
            if conflict_err.is_none() && !pre_existing_db_gaps.is_empty() {
                for g in &pre_existing_db_gaps {
                    if !g.is_conflict_gap()
                        || g.shim_generation_id != pre_shim_gen
                        || !expected_inst_opt.is_some_and(|exp| g.shim_instance_id.trim() == exp)
                    {
                        continue;
                    }
                    let c_seq = g.gap_start_seq;
                    let live_hex = ring_digests
                        .get(&c_seq)
                        .map(orbit_providers::driver::sha256_hex);
                    let journal_hex = observed_journal_digests.get(&c_seq).cloned();
                    let (cand_hex_opt, from_live_ring) = match (live_hex, journal_hex) {
                        (Some(lh), _) => (Some(lh), true),
                        (None, Some(jh)) => (Some(jh), false),
                        (None, None) => (None, false),
                    };
                    if let Some(cand_hex) = cand_hex_opt
                        && !g.digest_satisfies(&cand_hex, from_live_ring)
                    {
                        persisted_attribution_journals.clear();
                        persisted_attribution_earliest_seq = None;
                        persisted_attribution_dedup_through_seq = 0;
                        journal_covered_intervals.clear();
                        let (eff_exp, eff_rej) = g.effective_conflict_digests();
                        let is_anonymous_legacy_conflict = eff_exp.is_none() && eff_rej.is_empty();
                        conflict_err = Some(
                            orbit_providers::driver::ReattachMergeError::Conflict {
                                conflict_seq: c_seq,
                                // R31-01: For an anonymous legacy conflict lacking recorded
                                // digests, keep both digest fields empty so we NEVER pollute
                                // `rejected_frame_sha256` with a single rejected probe and weaken
                                // future fail-closed rejections!
                                journal_sha256: if is_anonymous_legacy_conflict {
                                    String::new()
                                } else {
                                    cand_hex
                                },
                                live_sha256: eff_exp.clone().unwrap_or_default(),
                                live_is_authoritative: eff_exp.is_some(),
                                detail: if is_anonymous_legacy_conflict {
                                    format!(
                                        "persisted legacy conflict at seq {c_seq} lacks recorded frame digest and cannot be resolved without live-ring authority"
                                    )
                                } else {
                                    format!(
                                        "persisted attribution journal frame at seq {c_seq} fails persisted conflict digest verification"
                                    )
                                },
                            },
                        );
                        break;
                    }
                }
            }

            let mut all_covered_intervals = journal_covered_intervals;
            if ring_earliest > 0 && ring_latest >= ring_earliest {
                all_covered_intervals.push((ring_earliest, ring_latest));
            }
            orbit_providers::driver::merge_seq_intervals(&mut all_covered_intervals);

            // R29-04 / R29-06 / R30-01 / R30-02: NEVER delete persisted
            // `unrecovered_turn_frame_gaps` at boot! Instead, identify turns whose persisted gaps
            // ALL strictly match this exact physical `(shim_generation_id, non-empty
            // shim_instance_id)`, are 100% covered by verified intervals starting strictly after
            // `confirmed_cur`, AND satisfy every persisted conflict frame digest, staging them for
            // atomic rebuild scoped strictly to `source_shim_seq > reconcile_after_shim_seq`!
            let mut eligible_gap_rebuilds: HashMap<String, GapRebuildTurnState> = HashMap::new();
            let mut legacy_open_blocked_turns: Vec<(String, u64)> = Vec::new();
            let mut required_frame_digests: HashMap<
                u64,
                orbit_providers::driver::RequiredFrameDigestCheck,
            > = HashMap::new();
            let mut has_current_gen_unrecovered_gap = pre_existing_db_gaps
                .iter()
                .any(|g| g.shim_generation_id.is_empty() || g.shim_generation_id == pre_shim_gen);
            if conflict_err.is_none() && !pre_existing_db_gaps.is_empty() {
                let mut gaps_by_turn: HashMap<String, Vec<&orbit_store::StoredTurnFrameGap>> =
                    HashMap::new();
                for g in &pre_existing_db_gaps {
                    gaps_by_turn.entry(g.turn_id.clone()).or_default().push(g);
                }
                for (tid, gaps_for_tid) in gaps_by_turn {
                    let all_match_identity = gaps_for_tid.iter().all(|g| {
                        !g.shim_generation_id.trim().is_empty()
                            && g.shim_generation_id == pre_shim_gen
                            && !g.shim_instance_id.trim().is_empty()
                            && expected_inst_opt.is_some_and(|exp| g.shim_instance_id.trim() == exp)
                    });
                    let all_covered = gaps_for_tid.iter().all(|g| {
                        orbit_providers::driver::compute_missing_seq_intervals(
                            g.gap_start_seq,
                            g.gap_end_seq,
                            &all_covered_intervals,
                        )
                        .is_empty()
                    });
                    let mut verified_gap_digests: Vec<orbit_store::VerifiedGapDigest> = Vec::new();
                    let mut all_digests_verified = true;
                    for g in &gaps_for_tid {
                        if !g.is_conflict_gap() {
                            continue;
                        }
                        let c_seq = g.gap_start_seq;
                        let live_hex = ring_digests
                            .get(&c_seq)
                            .map(orbit_providers::driver::sha256_hex);
                        let journal_hex = observed_journal_digests.get(&c_seq).cloned();
                        let (cand_hex_opt, from_live_ring) = match (live_hex, journal_hex) {
                            (Some(lh), _) => (Some(lh), true),
                            (None, Some(jh)) => (Some(jh), false),
                            (None, None) => (None, false),
                        };
                        match cand_hex_opt {
                            Some(cand_hex) if g.digest_satisfies(&cand_hex, from_live_ring) => {
                                verified_gap_digests.push(orbit_store::VerifiedGapDigest {
                                    seq: c_seq,
                                    frame_sha256: cand_hex,
                                    from_live_ring,
                                });
                            }
                            _ => {
                                all_digests_verified = false;
                                break;
                            }
                        }
                    }
                    let min_gap_start = gaps_for_tid
                        .iter()
                        .map(|g| g.gap_start_seq)
                        .min()
                        .unwrap_or(0);
                    let saved_reconcile = gaps_for_tid
                        .iter()
                        .filter(|g| g.reconcile_after_shim_seq > 0)
                        .map(|g| g.reconcile_after_shim_seq)
                        .min();
                    let reconcile_after_shim_seq = saved_reconcile
                        .map_or(confirmed_cur, |saved| saved.min(confirmed_cur))
                        .min(min_gap_start.saturating_sub(1));
                    if all_match_identity
                        && all_covered
                        && all_digests_verified
                        && !skip_replay_tail
                        && min_gap_start > confirmed_cur
                        && let Some(inst_str) = expected_inst_opt
                    {
                        // R31-02 / R32-01: Explicitly distinguish 3 snapshot states:
                        //   1. `Captured(snap)` -> authoritative pre-gap snapshot.
                        //   2. `ConfirmedNone` -> snapshot-aware build confirmed 0 open segments.
                        //   3. `LegacyMissing` (`NULL`/empty from pre-R31 schema) -> inspect open
                        //      rows for `tid`; if any open row straddles/predates the watermark or
                        //      lacks `first_source_shim_seq`, verify & strip the exact damaged
                        //      suffix from independent verified frames to recover the unique
                        //      confirmed prefix, or strictly FAIL CLOSED (preserving the existing
                        //      open row, gap, journals, and cursor untouched)!
                        let captured_snap = gaps_for_tid
                            .iter()
                            .find_map(|g| g.confirmed_open_segment.captured().cloned());
                        let has_legacy_missing = gaps_for_tid
                            .iter()
                            .any(|g| g.confirmed_open_segment.is_legacy_missing());
                        let (confirmed_open_segment, legacy_unverifiable) = if let Some(snap) =
                            captured_snap
                        {
                            (Some(snap), false)
                        } else if has_legacy_missing && reconcile_after_shim_seq > 0 {
                            let mut straddling_or_ambig: Vec<
                                &orbit_store::StoredOpenStreamingSegment,
                            > = Vec::new();
                            if let Some(segs) = pre_open_segs_by_turn.get(&tid) {
                                for seg in segs {
                                    let same_gen = seg.source_shim_gen.is_empty()
                                        || seg.source_shim_gen == pre_shim_gen;
                                    if !same_gen {
                                        continue;
                                    }
                                    let strictly_post_watermark = seg
                                        .has_explicit_first_source_shim_seq
                                        && seg.first_source_shim_seq > reconcile_after_shim_seq
                                        && seg.source_shim_seq > reconcile_after_shim_seq;
                                    if !strictly_post_watermark {
                                        straddling_or_ambig.push(seg);
                                    }
                                }
                            }
                            if straddling_or_ambig.is_empty() {
                                (None, false)
                            } else if straddling_or_ambig.len() > 1 {
                                (None, true)
                            } else {
                                let seg = straddling_or_ambig[0];
                                if !seg.has_explicit_first_source_shim_seq
                                    || seg.source_shim_seq == 0
                                    || seg.text.is_empty()
                                {
                                    (None, true)
                                } else if seg.source_shim_seq <= reconcile_after_shim_seq {
                                    (
                                        Some(orbit_store::ConfirmedOpenSegmentSnapshot {
                                            item_id: seg.item_id.clone(),
                                            timeline_seq: seg.timeline_seq,
                                            segment_index: parse_turn_segment_step(
                                                &seg.item_id,
                                                &tid,
                                            ),
                                            item_kind: "assistant_message".into(),
                                            confirmed_text: seg.text.clone(),
                                            confirmed_shim_seq: seg.source_shim_seq,
                                            first_source_shim_seq: seg.first_source_shim_seq,
                                        }),
                                        false,
                                    )
                                } else {
                                    let prov = summary.provider;
                                    let tid_d = tid.clone();
                                    let seg_d = seg.clone();
                                    let gap_ivs: Vec<(u64, u64)> = gaps_for_tid
                                        .iter()
                                        .map(|g| (g.gap_start_seq, g.gap_end_seq))
                                        .collect();
                                    let j_paths = persisted_attribution_journals.clone();
                                    let r_frames = peeked_ring_frames.clone();
                                    let aid_rpc = summary.agent_id.clone();
                                    let sgen_rpc = pre_shim_gen.clone();
                                    let sinst_rpc = inst_str.to_string();
                                    let rpc_bindings_for_gen = self
                                        .with_store(move |s| {
                                            s.list_shim_rpc_bindings(
                                                &aid_rpc, &sgen_rpc, &sinst_rpc,
                                            )
                                        })
                                        .await
                                        .unwrap_or_default();
                                    let target_prompt_rpc_key = rpc_bindings_for_gen
                                        .iter()
                                        .find(|b| b.kind == "prompt" && b.turn_id == tid_d)
                                        .map(|b| b.rpc_key.clone());
                                    let non_prompt_rpc_keys: std::collections::HashSet<String> =
                                        rpc_bindings_for_gen
                                            .iter()
                                            .filter(|b| {
                                                b.kind == "control"
                                                    || (b.kind == "prompt"
                                                        && !b.turn_id.is_empty()
                                                        && b.turn_id != tid_d)
                                            })
                                            .map(|b| b.rpc_key.clone())
                                            .collect();
                                    let turn_upper_seq_bound = shim_reattach_state
                                        .dispatched_prompts
                                        .iter()
                                        .chain(extra_queried_dispatched.iter())
                                        .filter(|r| {
                                            r.turn_id.as_deref() != Some(tid_d.as_str())
                                                && r.dispatched_after_seq >= seg_d.source_shim_seq
                                        })
                                        .map(|r| r.dispatched_after_seq)
                                        .min()
                                        .unwrap_or(u64::MAX);
                                    let derived = tokio::task::spawn_blocking(move || {
                                        derive_legacy_confirmed_open_segment_from_frames(
                                            prov,
                                            &tid_d,
                                            &seg_d,
                                            reconcile_after_shim_seq,
                                            &gap_ivs,
                                            &j_paths,
                                            &r_frames,
                                            target_prompt_rpc_key.as_deref(),
                                            &non_prompt_rpc_keys,
                                            turn_upper_seq_bound,
                                        )
                                    })
                                    .await
                                    .ok()
                                    .flatten();
                                    match derived {
                                        Some(snap) => (Some(snap), false),
                                        None => (None, true),
                                    }
                                }
                            }
                        } else {
                            (None, false)
                        };
                        if legacy_unverifiable {
                            has_current_gen_unrecovered_gap = true;
                            legacy_open_blocked_turns
                                .push((tid, reconcile_after_shim_seq.saturating_add(1)));
                            continue;
                        }
                        for g in &gaps_for_tid {
                            if g.is_conflict_gap() {
                                let (eff_exp, eff_rej) = g.effective_conflict_digests();
                                required_frame_digests.insert(
                                    g.gap_start_seq,
                                    orbit_providers::driver::RequiredFrameDigestCheck {
                                        require_live_ring_if_unconstrained: eff_exp.is_none()
                                            && eff_rej.is_empty(),
                                        expected_sha256: eff_exp,
                                        rejected_sha256s: eff_rej,
                                    },
                                );
                            }
                        }
                        eligible_gap_rebuilds.insert(
                            tid,
                            GapRebuildTurnState {
                                shim_generation_id: pre_shim_gen.clone(),
                                shim_instance_id: inst_str.to_string(),
                                required_gaps: gaps_for_tid
                                    .iter()
                                    .map(|g| (g.gap_start_seq, g.gap_end_seq))
                                    .collect(),
                                reconcile_after_shim_seq,
                                confirmed_open_segment,
                                verified_gap_digests,
                                verified_intervals: Vec::new(),
                                verified_through_seq: confirmed_cur,
                                staged_events: Vec::new(),
                                has_finalized_assistant: false,
                                settled_seen: false,
                                aborted: false,
                            },
                        );
                    }
                }
            }

            // Compute exact newly detected gaps (conflict positions OR uncovered pre-ring holes),
            // carrying structured `(expected_frame_sha256, rejected_frame_sha256)` (`R30-01`) and
            // `reconcile_after_shim_seq = confirmed_cur` (`R30-02`).
            struct MissingGapSpec {
                from: u64,
                to: u64,
                conflict_reason: Option<String>,
                expected_frame_sha256: Option<String>,
                rejected_frame_sha256: Option<String>,
            }
            let mut missing_entries: Vec<MissingGapSpec> = Vec::new();
            if let Some(ref err) = conflict_err {
                let err_str = err.to_string();
                let (exp_sha, rej_sha) = match err {
                    orbit_providers::driver::ReattachMergeError::Conflict {
                        journal_sha256,
                        live_sha256,
                        live_is_authoritative,
                        ..
                    } => {
                        let j_opt = (!journal_sha256.trim().is_empty())
                            .then(|| journal_sha256.trim().to_string());
                        let l_opt = (!live_sha256.trim().is_empty())
                            .then(|| live_sha256.trim().to_string());
                        if *live_is_authoritative {
                            (l_opt, j_opt)
                        } else {
                            let mut disputed: Vec<String> = Vec::new();
                            if let Some(j) = j_opt {
                                disputed.push(j);
                            }
                            if let Some(l) = l_opt
                                && !disputed.contains(&l)
                            {
                                disputed.push(l);
                            }
                            (None, (!disputed.is_empty()).then(|| disputed.join(",")))
                        }
                    }
                    orbit_providers::driver::ReattachMergeError::Integrity { .. } => (None, None),
                };
                if let Some(c_seq) = err.seq() {
                    missing_entries.push(MissingGapSpec {
                        from: c_seq,
                        to: c_seq,
                        conflict_reason: Some(err_str),
                        expected_frame_sha256: exp_sha,
                        rejected_frame_sha256: rej_sha,
                    });
                } else {
                    let hi = ring_latest
                        .max(persisted_attribution_dedup_through_seq)
                        .max(confirmed_cur.saturating_add(1));
                    missing_entries.push(MissingGapSpec {
                        from: confirmed_cur.saturating_add(1),
                        to: hi,
                        conflict_reason: Some(err_str),
                        expected_frame_sha256: exp_sha,
                        rejected_frame_sha256: rej_sha,
                    });
                }
            } else if !skip_replay_tail && ring_earliest > confirmed_cur.saturating_add(1) {
                for (lo, hi) in orbit_providers::driver::compute_missing_seq_intervals(
                    confirmed_cur.saturating_add(1),
                    ring_earliest.saturating_sub(1),
                    &all_covered_intervals,
                ) {
                    missing_entries.push(MissingGapSpec {
                        from: lo,
                        to: hi,
                        conflict_reason: None,
                        expected_frame_sha256: None,
                        rejected_frame_sha256: None,
                    });
                }
            }

            let mut newly_detected_gap_records: Vec<orbit_store::StoredTurnFrameGap> = Vec::new();
            if !missing_entries.is_empty() {
                let mut all_dispatched: Vec<(u64, String)> = Vec::new();
                let mut seen_d_mids = std::collections::HashSet::new();
                for r in extra_queried_dispatched
                    .iter()
                    .chain(shim_reattach_state.dispatched_prompts.iter())
                {
                    if seen_d_mids.insert(r.message_id.clone())
                        && let Some(tid) = r
                            .turn_id
                            .as_deref()
                            .map(str::trim)
                            .filter(|t| !t.is_empty())
                    {
                        all_dispatched.push((r.dispatched_after_seq, tid.to_string()));
                    }
                }
                all_dispatched.sort_by_key(|(s, _)| *s);
                let latest_bound = ring_latest
                    .max(ring_earliest)
                    .max(persisted_attribution_dedup_through_seq);
                let gap_inst_str = expected_inst_opt.unwrap_or("").to_string();
                let capture_confirmed_open_segment =
                    |tid: &str,
                     gap_start: u64|
                     -> Option<orbit_store::ConfirmedOpenSegmentSnapshot> {
                        let segs = pre_open_segs_by_turn.get(tid)?;
                        segs.iter()
                            .rev()
                            .find(|seg| {
                                if seg.item_id.trim().is_empty() || seg.text.is_empty() {
                                    return false;
                                }
                                let same_gen = seg.source_shim_gen.is_empty()
                                    || seg.source_shim_gen == pre_shim_gen;
                                if !same_gen {
                                    return false;
                                }
                                let eff_first = if seg.first_source_shim_seq > 0 {
                                    seg.first_source_shim_seq
                                } else {
                                    seg.source_shim_seq
                                };
                                seg.source_shim_seq > 0
                                    && seg.source_shim_seq <= confirmed_cur
                                    && seg.source_shim_seq < gap_start
                                    && eff_first <= seg.source_shim_seq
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
                                    segment_index: parse_turn_segment_step(&seg.item_id, tid),
                                    item_kind: "assistant_message".into(),
                                    confirmed_text: seg.text.clone(),
                                    confirmed_shim_seq: seg.source_shim_seq,
                                    first_source_shim_seq: eff_first,
                                }
                            })
                    };
                for spec in missing_entries {
                    let missing_from = spec.from;
                    let missing_to = spec.to;
                    let conflict_reason_opt = spec.conflict_reason;
                    let is_conflict = conflict_reason_opt.is_some();
                    // R29-02 defense-in-depth: an open segment ONLY covers `[missing_from,
                    // missing_to]` if it is legacy unsequenced (`source_shim_seq == 0`) OR it
                    // actually started AT OR BEFORE `missing_from` (`effective_first_seq <= missing_from`)
                    // AND extends through `missing_to`! A partial suffix (`first_seq = 262,
                    // covered_through = 517`) NEVER covers a missing prefix `5..=261`!
                    let has_active_legacy_or_covered = |tid: &str| -> bool {
                        if is_conflict {
                            return false;
                        }
                        if pre_existing_db_gaps.iter().any(|g| g.turn_id == tid) {
                            return false;
                        }
                        if let Some(segs) = pre_open_segs_by_turn.get(tid) {
                            for seg in segs {
                                if seg.source_shim_seq == 0 {
                                    return true;
                                }
                                let same_gen = seg.source_shim_gen.is_empty()
                                    || seg.source_shim_gen == pre_shim_gen;
                                let eff_first = if seg.first_source_shim_seq > 0 {
                                    seg.first_source_shim_seq
                                } else {
                                    seg.source_shim_seq
                                };
                                if same_gen
                                    && eff_first > 0
                                    && eff_first <= missing_from
                                    && seg.source_shim_seq >= missing_to
                                {
                                    return true;
                                }
                            }
                        }
                        false
                    };
                    let mut matched_any = false;
                    for idx in 0..all_dispatched.len() {
                        let (dseq, ref tid) = all_dispatched[idx];
                        if pre_settled_turn_ids.contains(tid) || has_active_legacy_or_covered(tid) {
                            continue;
                        }
                        let next_dseq = all_dispatched
                            .get(idx + 1)
                            .map(|(ns, _)| *ns)
                            .unwrap_or(latest_bound.max(missing_to));
                        if dseq < missing_to && next_dseq >= missing_from {
                            let g_start = missing_from.max(dseq.saturating_add(1));
                            let g_end = missing_to.min(next_dseq);
                            if g_start <= g_end {
                                matched_any = true;
                                let reason = conflict_reason_opt.clone().unwrap_or_else(|| {
                                    format!(
                                        "missing unconfirmed shim frames {g_start}..={g_end} (confirmed_cursor={confirmed_cur}, earliest_buffered_seq={ring_earliest})"
                                    )
                                });
                                newly_detected_gap_records.push(orbit_store::StoredTurnFrameGap {
                                    agent_id: summary.agent_id.clone(),
                                    turn_id: tid.clone(),
                                    shim_generation_id: pre_shim_gen.clone(),
                                    shim_instance_id: gap_inst_str.clone(),
                                    gap_start_seq: g_start,
                                    gap_end_seq: g_end,
                                    reason,
                                    expected_frame_sha256: spec.expected_frame_sha256.clone(),
                                    rejected_frame_sha256: spec.rejected_frame_sha256.clone(),
                                    reconcile_after_shim_seq: confirmed_cur,
                                    confirmed_open_segment:
                                        orbit_store::GapOpenSegmentSnapshotState::from_option(
                                            capture_confirmed_open_segment(tid, g_start),
                                        ),
                                });
                            }
                        }
                    }
                    if !matched_any
                        && let Some(ref active_tid) = pre_active_tid_hint
                        && !pre_settled_turn_ids.contains(active_tid)
                        && !has_active_legacy_or_covered(active_tid)
                        && !all_dispatched
                            .iter()
                            .any(|(ds, t)| t == active_tid && *ds >= missing_to)
                    {
                        let reason = conflict_reason_opt.clone().unwrap_or_else(|| {
                            format!(
                                "missing unconfirmed shim frames {missing_from}..={missing_to} (confirmed_cursor={confirmed_cur}, earliest_buffered_seq={ring_earliest})"
                            )
                        });
                        newly_detected_gap_records.push(orbit_store::StoredTurnFrameGap {
                            agent_id: summary.agent_id.clone(),
                            turn_id: active_tid.clone(),
                            shim_generation_id: pre_shim_gen.clone(),
                            shim_instance_id: gap_inst_str.clone(),
                            gap_start_seq: missing_from,
                            gap_end_seq: missing_to,
                            reason,
                            expected_frame_sha256: spec.expected_frame_sha256.clone(),
                            rejected_frame_sha256: spec.rejected_frame_sha256.clone(),
                            reconcile_after_shim_seq: confirmed_cur,
                            confirmed_open_segment:
                                orbit_store::GapOpenSegmentSnapshotState::from_option(
                                    capture_confirmed_open_segment(active_tid, missing_from),
                                ),
                        });
                    }
                }
            }

            // R29-02 / R30-01: Persist ALL newly detected gaps atomically BEFORE touching
            // `pending_prompt_dispatches`, `AckDispatched`, notices, journals, or spawning the
            // provider! Propagate ANY SQLite write error directly to the caller!
            let newly_inserted_gaps = if !newly_detected_gap_records.is_empty() {
                has_current_gen_unrecovered_gap = true;
                let batch = newly_detected_gap_records;
                self.try_store(move |s| s.record_unrecovered_turn_frame_gaps_atomic(&batch))
                    .await?
            } else {
                Vec::new()
            };
            if conflict_err.is_some() {
                has_current_gen_unrecovered_gap = true;
            }

            // R30-03 / R32-01 / R33-02: Build per-turn persistence fences for:
            //   1. Every unverifiable legacy open-segment gap turn (`legacy_open_blocked_turns`);
            //   2. Every same-gen conflict turn NOT eligible for verified full-evidence rebuild;
            //   3. EVERY turn that ALREADY has a persisted same-gen unrecovered gap AND an
            //      existing published open (`streaming = true`) assistant row in SQLite, whenever
            //      the turn has NOT qualified for verified full-evidence atomic rebuild (e.g.
            //      restored partial journal still missing frame 232). Fencing unconfirmed writes
            //      `> reconcile_after_shim_seq` guarantees the published open row's `seq` and
            //      payload SHA-256 NEVER move or mutate while new `[reattach_frame_gap_detected]`
            //      notices append normally and unrelated follow-up turns (`E`) settle cleanly!
            let mut conflict_blocked_turns: HashMap<String, ConflictTurnFence> = HashMap::new();
            for (blocked_tid, block_from) in legacy_open_blocked_turns {
                let bf = block_from.max(1);
                conflict_blocked_turns.insert(
                    blocked_tid,
                    ConflictTurnFence {
                        shim_generation_id: pre_shim_gen.clone(),
                        shim_instance_id: expected_inst_opt.unwrap_or("").to_string(),
                        first_unresolved_conflict_seq: bf,
                        block_from_shim_seq: bf,
                    },
                );
            }
            for g in &pre_existing_db_gaps {
                if eligible_gap_rebuilds.contains_key(&g.turn_id)
                    || (!g.shim_generation_id.is_empty() && g.shim_generation_id != pre_shim_gen)
                {
                    continue;
                }
                let has_existing_open_row =
                    pre_open_segs_by_turn.get(&g.turn_id).is_some_and(|segs| {
                        segs.iter().any(|seg| {
                            seg.source_shim_gen.is_empty() || seg.source_shim_gen == pre_shim_gen
                        })
                    });
                if !has_existing_open_row {
                    continue;
                }
                let rec_after = if g.reconcile_after_shim_seq > 0 {
                    g.reconcile_after_shim_seq.min(confirmed_cur)
                } else {
                    confirmed_cur
                }
                .min(g.gap_start_seq.saturating_sub(1));
                let block_from = rec_after.saturating_add(1).max(1);
                conflict_blocked_turns
                    .entry(g.turn_id.clone())
                    .and_modify(|fence| {
                        fence.first_unresolved_conflict_seq =
                            fence.first_unresolved_conflict_seq.min(block_from);
                        fence.block_from_shim_seq = fence.block_from_shim_seq.min(block_from);
                    })
                    .or_insert(ConflictTurnFence {
                        shim_generation_id: pre_shim_gen.clone(),
                        shim_instance_id: expected_inst_opt.unwrap_or("").to_string(),
                        first_unresolved_conflict_seq: block_from,
                        block_from_shim_seq: block_from,
                    });
            }
            let pre_ring_missing_after_quarantine = ring_earliest > confirmed_cur.saturating_add(1)
                && persisted_attribution_journals.is_empty();
            for g in pre_existing_db_gaps
                .iter()
                .chain(newly_inserted_gaps.iter())
            {
                if !g.is_conflict_gap()
                    || eligible_gap_rebuilds.contains_key(&g.turn_id)
                    || (!g.shim_generation_id.is_empty() && g.shim_generation_id != pre_shim_gen)
                {
                    continue;
                }
                let first_c = g.gap_start_seq.max(1);
                let block_from = if pre_ring_missing_after_quarantine {
                    confirmed_cur.saturating_add(1).min(first_c)
                } else {
                    first_c
                };
                conflict_blocked_turns
                    .entry(g.turn_id.clone())
                    .and_modify(|fence| {
                        fence.first_unresolved_conflict_seq =
                            fence.first_unresolved_conflict_seq.min(first_c);
                        fence.block_from_shim_seq = fence.block_from_shim_seq.min(block_from);
                    })
                    .or_insert(ConflictTurnFence {
                        shim_generation_id: pre_shim_gen.clone(),
                        shim_instance_id: expected_inst_opt.unwrap_or("").to_string(),
                        first_unresolved_conflict_seq: first_c,
                        block_from_shim_seq: block_from,
                    });
            }

            Some(PreBootReattachAudit {
                attr_spill_dir: attr_spill_dir_pre.clone(),
                attr_journal_prefix,
                existing_db_gaps: pre_existing_db_gaps,
                newly_inserted_gaps,
                persisted_attribution_journals,
                persisted_attribution_earliest_seq,
                persisted_attribution_dedup_through_seq,
                stale_covered_journal_paths,
                eligible_gap_rebuilds,
                conflict_blocked_turns,
                required_frame_digests,
                has_current_gen_unrecovered_gap,
            })
        } else {
            None
        };

        Ok(ReattachProbeOutcome {
            shim_reattach_state,
            extra_queried_dispatched,
            reattach_write_statuses,
            pre_audit,
        })
    }

    #[allow(clippy::too_many_arguments)]
    async fn load_driver_boot_store_snapshot(
        &self,
        aid_boot: String,
        profile_id_boot: Option<String>,
        latest_seq_boot: u64,
        mut status_boot: AgentStatus,
        generated_shim_gen_boot: String,
        need_fallback_handoff: bool,
        reattach_existing_shim: bool,
        shim_reattach_state: &orbit_shim::ShimReattachState,
        extra_queried_dispatched: &[orbit_shim::DispatchedPromptRecord],
        reattach_write_statuses: HashMap<String, orbit_shim::ShimWriteStatus>,
    ) -> anyhow::Result<Box<DriverBootStoreSnapshot>> {
        let shim_reattach_boot = shim_reattach_state.clone();
        let extra_queried_boot = extra_queried_dispatched.to_vec();
        let reattach_write_statuses_boot = reattach_write_statuses;
        let reattach_write_statuses_inst = shim_reattach_state.shim_instance_id.clone();
        let boot = self
            .try_store(move |s| -> anyhow::Result<Box<DriverBootStoreSnapshot>> {
                let extra_dir_strs = s.get_agent_extra_dirs(&aid_boot).unwrap_or_default();
                let profile = profile_id_boot
                    .as_deref()
                    .and_then(|pid| s.get_profile(pid).ok().flatten());
                let persisted_running_bg_tasks: Vec<PersistedBackgroundTask> = s
                    .list_open_running_tool_calls(&aid_boot)
                    .unwrap_or_default()
                    .into_iter()
                    .map(|(call_id, detail, info)| PersistedBackgroundTask {
                        call_id,
                        detail,
                        info,
                    })
                    .collect();
                let persisted_shim_instance_id = s.get_agent_shim_instance_id(&aid_boot);
                // R15-04 / R19-01: Fail closed BEFORE spawning the provider/shim or touching
                // `live_agents` whenever persisting/reading `shim_cursor_generation` fails in
                // SQLite! Always preserve the true continuous `confirmed_shim_cursor` — NEVER
                // fast-forward across unconfirmed frames using `MAX(source_shim_seq)`!
                let (shim_after_seq, shim_generation_id) = if reattach_existing_shim {
                    let (existing_cursor, eff_gen) =
                        s.ensure_agent_shim_generation(&aid_boot, &generated_shim_gen_boot)?;
                    let after_seq = match existing_cursor {
                        Some(seq) => Some(seq),
                        None if latest_seq_boot > 0 => Some(u64::MAX),
                        None => None,
                    };
                    (after_seq, eff_gen)
                } else {
                    s.reset_agent_shim_generation(&aid_boot, &generated_shim_gen_boot)?;
                    (None, generated_shim_gen_boot)
                };
                let (
                    persisted_active_turn_id,
                    persisted_prior_settled_turn_id,
                    delivered_pending_dispatches,
                    persisted_turn_step_seq,
                    persisted_turn_step_seqs,
                    persisted_historical_open_segments,
                    persisted_pending_permissions,
                    persisted_open_assistant_segments,
                    main_finalized_item_ids,
                    persisted_deferred_prompts,
                    persisted_in_flight_prompts,
                    persisted_settled_turn_ids,
                    settled_within_confirmed_cursor,
                    acked_reconciled_message_ids,
                    active_replay_checkpoints,
                    extra_checkpoint_tails,
                    max_settled_shim_seq,
                    active_pending_dispatch_turn_ids,
                    healed_phantom_broadcast,
                ) = if reattach_existing_shim {
                    let confirmed_cur = shim_after_seq.filter(|&c| c < u64::MAX).unwrap_or(0);
                    // Conditional self-healing for pre-contaminated phantom `Running` sessions left
                    // behind by an older daemon bug: when the shim has zero unconsumed frames
                    // (`latest_seq <= confirmed_cur`) AND all 5 mathematical proof conditions hold
                    // (last two status_changed rows are `Idle@N -> Running(old_turn)@N` on the
                    // same shim generation, `old_turn` existed before `Idle@N`, zero real activity
                    // followed `Idle@N`, and no pending prompt dispatch exists), heal back to `Idle`
                    // BEFORE inferring active turns or spawning the driver. Genuine silent
                    // long-thinking turns never satisfy these 5 conditions and remain untouched.
                    let healed_phantom_broadcast = if matches!(status_boot, AgentStatus::Running { .. })
                        && shim_reattach_boot
                            .latest_seq
                            .is_some_and(|latest| latest <= confirmed_cur)
                        && let Some((phantom_tid, phantom_sseq, healed_ev, healed_ag)) = s
                            .detect_and_heal_phantom_resurrected_running_turn(
                                &aid_boot,
                                &shim_generation_id,
                            )?
                    {
                        tracing::warn!(
                            agent_id = %aid_boot,
                            turn_id = %phantom_tid,
                            shim_seq = phantom_sseq,
                            "Cold reattach detected phantom resurrected Running turn with zero new frames; atomically healed to Idle"
                        );
                        status_boot = AgentStatus::Idle;
                        Some((healed_ev, healed_ag))
                    } else {
                        None
                    };
                    let settled_turn_ids = s.try_list_settled_turn_ids(&aid_boot)?;
                    let max_settled_shim_seq =
                        s.max_settled_status_shim_seq(&aid_boot, &shim_generation_id)?;
                    let settled_within_cursor = s.list_turns_settled_within_confirmed_cursor(
                        &aid_boot,
                        &shim_generation_id,
                        confirmed_cur,
                        &settled_turn_ids,
                    );
                    let turn_step_seqs = s.list_max_turn_segment_steps_through_cursor(
                        &aid_boot,
                        &shim_generation_id,
                        confirmed_cur,
                    );
                    let mut persisted_perms: Vec<
                        orbit_providers::driver::PersistedPendingPermission,
                    > = s
                        .list_pending_permission_requests(Some(&aid_boot))
                        .unwrap_or_default()
                        .into_iter()
                        .filter(|p| {
                            p.shim_generation_id.is_empty()
                                || p.shim_generation_id == shim_generation_id
                        })
                        .map(|p| orbit_providers::driver::PersistedPendingPermission {
                            request_id: p.request_id,
                            turn_id: p.turn_id,
                            source_shim_seq: p.source_shim_seq,
                            provider_rpc_id_json: p.provider_rpc_id_json,
                            provider_routing_json: p.provider_routing_json,
                            resolved: false,
                        })
                        .collect();
                    // R21-03: Also pass same-generation terminal resolved permission identities so
                    // lagged-cursor replays reuse the original ID and NEVER mint a second UUID or
                    // reopen a pending gate!
                    for r in s
                        .list_resolved_permission_requests_for_generation(
                            &aid_boot,
                            &shim_generation_id,
                        )
                        .unwrap_or_default()
                    {
                        persisted_perms.push(orbit_providers::driver::PersistedPendingPermission {
                            request_id: r.request_id,
                            turn_id: r.turn_id,
                            source_shim_seq: r.source_shim_seq,
                            provider_rpc_id_json: r.provider_rpc_id_json,
                            provider_routing_json: "{}".to_string(),
                            resolved: true,
                        });
                    }
                    // R16-01 / R16-03 / R17-02 / R17-03 / R18-02 / R18-05: Reconcile unverified
                    // `'prepared'` rows via the SINGLE shared generation-checked predicate
                    // (`evaluate_pending_dispatch_against_shim`). Cross-generation rows (e.g. S1
                    // row observed during S2 reattach) and pre-upgrade empty-generation rows are
                    // NEVER cancelled by a new shim's negative absence list!
                    let raw_deferred = s.list_driver_deferred_prompts(&aid_boot)?;
                    let mut acked_mids: Vec<String> = Vec::new();
                    let mut in_flight_prompts: Vec<
                        orbit_providers::driver::UncertainPromptDispatch,
                    > = Vec::new();
                    if shim_reattach_boot.prompt_tracking
                        || !reattach_write_statuses_boot.is_empty()
                    {
                        let queued_mids: std::collections::HashSet<&str> =
                            raw_deferred.iter().map(|d| d.message_id.as_str()).collect();
                        let unverified = s
                            .list_unverified_pending_prompt_dispatches(&aid_boot)
                            .unwrap_or_default();
                        for u in unverified {
                            let same_nonempty_gen = !u.shim_generation_id.trim().is_empty()
                                && u.shim_generation_id == shim_generation_id;
                            let live_inst_for_reconcile = reattach_write_statuses_inst
                                .as_deref()
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .unwrap_or(persisted_shim_instance_id.trim());
                            let same_physical_inst = u.shim_instance_id.trim().is_empty()
                                || (!live_inst_for_reconcile.is_empty()
                                    && u.shim_instance_id.trim() == live_inst_for_reconcile);
                            if same_nonempty_gen
                                && same_physical_inst
                                && let Some(status) =
                                    reattach_write_statuses_boot.get(&u.message_id)
                            {
                                match status {
                                    orbit_shim::ShimWriteStatus::InFlight { .. } => {
                                        // R24-01 / R24-02: Write is actively blocked/queued in
                                        // `child_stdin`; NEVER cancel `'prepared'` and seed the
                                        // driver's `UncertainPromptTracker` so deferred prompts
                                        // and new sends serialize strictly behind it.
                                        in_flight_prompts.push(
                                            orbit_providers::driver::UncertainPromptDispatch {
                                                turn_id: u.turn_id.clone(),
                                                message_id: Some(u.message_id.clone()),
                                                message_ids: Vec::new(),
                                                prompt: u.visible_text.clone(),
                                                rpc_key: None,
                                                rpc_u64: None,
                                                is_mid_turn_inject: false,
                                                codex_next_had_plan_collab: false,
                                            },
                                        );
                                        continue;
                                    }
                                    orbit_shim::ShimWriteStatus::Delivered { .. } => {
                                        if s.mark_pending_prompt_dispatch_delivered(
                                            &aid_boot,
                                            &u.message_id,
                                        )
                                        .is_ok()
                                        {
                                            acked_mids.push(u.message_id.clone());
                                        }
                                        let _ = s.mark_driver_deferred_prompt_activated(
                                            &aid_boot,
                                            Some(&u.message_id),
                                            &u.turn_id,
                                        );
                                        continue;
                                    }
                                    orbit_shim::ShimWriteStatus::Failed { .. } => {
                                        if !queued_mids.contains(u.message_id.as_str()) {
                                            let _ = s.cancel_unsent_prompt_dispatch(
                                                &aid_boot,
                                                &u.message_id,
                                                &u.turn_id,
                                            );
                                        }
                                        continue;
                                    }
                                    orbit_shim::ShimWriteStatus::Unknown
                                    | orbit_shim::ShimWriteStatus::NotDelivered => {}
                                }
                            }
                            if !shim_reattach_boot.prompt_tracking {
                                continue;
                            }
                            match evaluate_pending_dispatch_against_shim(
                                &u,
                                &shim_generation_id,
                                live_inst_for_reconcile,
                                &shim_reattach_boot,
                                &extra_queried_boot,
                                queued_mids.contains(u.message_id.as_str()),
                            ) {
                                ShimPendingDispatchVerdict::VerifiedDeliveredByShim => {
                                    if s.mark_pending_prompt_dispatch_delivered(
                                        &aid_boot,
                                        &u.message_id,
                                    )
                                    .is_ok()
                                    {
                                        acked_mids.push(u.message_id.clone());
                                    }
                                    let _ = s.mark_driver_deferred_prompt_activated(
                                        &aid_boot,
                                        Some(&u.message_id),
                                        &u.turn_id,
                                    );
                                }
                                ShimPendingDispatchVerdict::ProvablyUnsentBySameShim => {
                                    let _ = s.cancel_unsent_prompt_dispatch(
                                        &aid_boot,
                                        &u.message_id,
                                        &u.turn_id,
                                    );
                                }
                                ShimPendingDispatchVerdict::Unprovable => {}
                            }
                        }
                    }

                    // R15-03: Load ALL delivered-but-unfinalized prompt dispatches (oldest-first)
                    // separately from `infer_reattach_active_turn_id` so older unfinalized turns
                    // never clobber a newer active turn B.
                    let delivered_list = s
                        .list_delivered_pending_prompt_dispatches(&aid_boot)
                        .unwrap_or_default();
                    let delivered_with_tails: Vec<_> = delivered_list
                        .into_iter()
                        .map(|d| {
                            let tail = s
                                .load_turn_replay_tail_after(&aid_boot, &d.message_id, 0)
                                .unwrap_or_default();
                            (d, tail)
                        })
                        .collect();
                    let active_checkpoints = s
                        .list_active_turn_replay_checkpoints(&aid_boot)
                        .unwrap_or_default();
                    let mut extra_tails: HashMap<
                        String,
                        Vec<orbit_store::StoredTurnReplayTailRecord>,
                    > = HashMap::new();
                    for cp in &active_checkpoints {
                        if !delivered_with_tails
                            .iter()
                            .any(|(d, _)| d.message_id == cp.message_id)
                        {
                            let tail = s
                                .load_turn_replay_tail_after(&aid_boot, &cp.message_id, 0)
                                .unwrap_or_default();
                            if !tail.is_empty() {
                                extra_tails.insert(cp.message_id.clone(), tail);
                            }
                        }
                    }
                    let future_dispatched_tids: std::collections::HashSet<String> =
                        extra_queried_boot
                            .iter()
                            .chain(shim_reattach_boot.dispatched_prompts.iter())
                            .filter(|r| r.dispatched_after_seq > confirmed_cur)
                            .filter_map(|r| r.turn_id.as_deref())
                            .map(str::trim)
                            .filter(|t| !t.is_empty())
                            .map(ToOwned::to_owned)
                            .collect();
                    let raw_active_tid = s.infer_reattach_active_turn_id_excluding(
                        &aid_boot,
                        &status_boot,
                        &future_dispatched_tids,
                    );
                    // R29-06: When `status_boot` is idle/non-busy, NEVER mistake an older
                    // physical shim generation's permanently-open gap turn (`unrecovered_turn_frame_gaps`
                    // bound to a different `shim_generation_id`) for an in-flight turn on the new shim!
                    let active_tid = match raw_active_tid {
                        Some(ref tid) if !status_boot.is_foreground_busy() => {
                            let foreign_gen_gap = s
                                .list_unrecovered_turn_frame_gaps(&aid_boot)
                                .unwrap_or_default()
                                .into_iter()
                                .any(|g| {
                                    g.turn_id == *tid
                                        && !g.shim_generation_id.trim().is_empty()
                                        && g.shim_generation_id != shim_generation_id
                                });
                            if foreign_gen_gap {
                                None
                            } else {
                                raw_active_tid
                            }
                        }
                        other => other,
                    };
                    let prior_settled_tid = if active_tid.is_none() {
                        s.latest_committed_turn_id_excluding(&aid_boot, &future_dispatched_tids)
                    } else {
                        None
                    };
                    let step_seq = active_tid
                        .as_deref()
                        .and_then(|tid| turn_step_seqs.get(tid).copied())
                        .unwrap_or(0);
                    let open_segs = s.list_open_streaming_assistant_segments_with_source(
                        &aid_boot,
                        active_tid.as_deref(),
                    );
                    // R21-01: Load still-open (`streaming == true`) segments across ALL turns so
                    // historical recovery turns interrupted mid-message resume their exact
                    // original `item_id` and accumulated prefix instead of truncating or splitting
                    // into `_2`.
                    let mut historical_open_by_turn: HashMap<
                        String,
                        Vec<orbit_providers::driver::PersistedOpenSegment>,
                    > = HashMap::new();
                    for (tid, segs) in s.list_open_streaming_assistant_segments_by_turn(
                        &aid_boot,
                        &shim_generation_id,
                    ) {
                        if active_tid.as_deref() == Some(tid.as_str()) {
                            continue;
                        }
                        let mapped: Vec<orbit_providers::driver::PersistedOpenSegment> = segs
                            .into_iter()
                            .map(|seg| {
                                let same_gen = seg.source_shim_gen.is_empty()
                                    || seg.source_shim_gen == shim_generation_id;
                                let same_gen_seq = if seg.source_shim_seq > 0 && same_gen {
                                    seg.source_shim_seq
                                } else {
                                    0
                                };
                                let same_gen_first_seq = if same_gen {
                                    if seg.first_source_shim_seq > 0 {
                                        seg.first_source_shim_seq
                                    } else {
                                        same_gen_seq
                                    }
                                } else {
                                    0
                                };
                                orbit_providers::driver::PersistedOpenSegment {
                                    item_id: seg.item_id,
                                    text: seg.text,
                                    covered_through_shim_seq: same_gen_seq,
                                    first_source_shim_seq: same_gen_first_seq,
                                }
                            })
                            .collect();
                        if !mapped.is_empty() {
                            historical_open_by_turn.insert(tid, mapped);
                        }
                    }
                    let finalized_item_ids = active_tid
                        .as_deref()
                        .map(|tid| s.list_finalized_assistant_item_ids(&aid_boot, tid))
                        .unwrap_or_default();

                    // R15-01 / R16-01 / R17-01 / R19-04: Reconcile `driver_deferred_prompts`
                    // against SQLite settled turns. Any turn ALREADY finalized in SQLite
                    // (`settled_turn_ids`) is immediately cleared; unsettled turns remain in
                    // `deferred_prompts` so `hydrate_persisted_deferred_prompts` (given BOTH
                    // `AttachAck` + `QueryDispatched` hits) either resumes their original in-flight
                    // execution or dispatches them exact-once after the active turn settles!
                    let mut deferred_prompts: Vec<PersistedDeferredPrompt> = Vec::new();
                    for d in raw_deferred {
                        if settled_turn_ids.contains(&d.turn_id) {
                            let _ = s.mark_driver_deferred_prompt_activated(
                                &aid_boot,
                                Some(&d.message_id),
                                &d.turn_id,
                            );
                            continue;
                        }
                        deferred_prompts.push(PersistedDeferredPrompt {
                            message_id: d.message_id,
                            turn_id: d.turn_id,
                            priority: DeferredPromptPriority::from_str_lossy(&d.priority_kind),
                            prompt: d.prompt_text,
                            origin: serde_json::from_str(&d.origin_json)
                                .unwrap_or(PromptOrigin::Human),
                            behavior: serde_json::from_str(&d.behavior_json)
                                .unwrap_or(ActiveTurnBehavior::Steer),
                            message_ids: d.message_ids,
                        });
                    }

                    let mut active_pending_dispatch_turn_ids: std::collections::HashSet<String> =
                        delivered_with_tails
                            .iter()
                            .map(|(d, _)| d.turn_id.clone())
                            .filter(|t| !t.trim().is_empty())
                            .collect();
                    for inf in &in_flight_prompts {
                        if !inf.turn_id.trim().is_empty() {
                            active_pending_dispatch_turn_ids.insert(inf.turn_id.clone());
                        }
                    }

                    // R19-01: NEVER fast-forward `shim_after_seq` past `confirmed_shim_cursor`
                    // using `MAX(source_shim_seq)`! Reattach ALWAYS replays from the true
                    // continuous confirmed cursor (`shim_after_seq`), deduplicating already-
                    // persisted events idempotently in SQLite while recovering any earlier failed
                    // reply or tool record still retained in the surviving shim ring buffer.
                    (
                        active_tid,
                        prior_settled_tid,
                        delivered_with_tails,
                        step_seq,
                        turn_step_seqs,
                        historical_open_by_turn,
                        persisted_perms,
                        open_segs,
                        finalized_item_ids,
                        deferred_prompts,
                        in_flight_prompts,
                        settled_turn_ids,
                        settled_within_cursor,
                        acked_mids,
                        active_checkpoints,
                        extra_tails,
                        max_settled_shim_seq,
                        active_pending_dispatch_turn_ids,
                        healed_phantom_broadcast,
                    )
                } else {
                    let _ = s.clear_pending_permission_requests_for_agent(&aid_boot);
                    (
                        None,
                        None,
                        Vec::new(),
                        0,
                        HashMap::new(),
                        HashMap::new(),
                        Vec::new(),
                        Vec::new(),
                        std::collections::HashSet::new(),
                        Vec::new(),
                        Vec::new(),
                        std::collections::HashSet::new(),
                        std::collections::HashSet::new(),
                        Vec::new(),
                        Vec::new(),
                        HashMap::new(),
                        0,
                        std::collections::HashSet::new(),
                        None,
                    )
                };
                let store_fallback_handoff = if need_fallback_handoff {
                    Self::build_handoff_context_from_store(s, &aid_boot)
                } else {
                    None
                };
                Ok(Box::new(DriverBootStoreSnapshot {
                    extra_dir_strs,
                    profile,
                    persisted_running_bg_tasks,
                    shim_after_seq,
                    shim_generation_id,
                    persisted_shim_instance_id,
                    persisted_active_turn_id,
                    persisted_prior_settled_turn_id,
                    delivered_pending_dispatches,
                    persisted_turn_step_seq,
                    persisted_turn_step_seqs,
                    persisted_historical_open_segments,
                    persisted_pending_permissions,
                    persisted_open_assistant_segments,
                    main_finalized_item_ids,
                    persisted_deferred_prompts,
                    persisted_in_flight_prompts,
                    persisted_settled_turn_ids,
                    settled_within_confirmed_cursor,
                    acked_reconciled_message_ids,
                    active_replay_checkpoints,
                    extra_checkpoint_tails,
                    store_fallback_handoff,
                    effective_boot_status: status_boot,
                    max_settled_shim_seq,
                    active_pending_dispatch_turn_ids,
                    healed_phantom_broadcast,
                }))
            })
            .await?;

        Ok(boot)
    }

    #[allow(clippy::too_many_arguments)]
    async fn hydrate_driver_reattach_state(
        &self,
        summary: &AgentSummary,
        shim_socket: &Path,
        reattach_existing_shim: bool,
        confirmed_shim_after_seq: Option<u64>,
        shim_generation_id: &str,
        persisted_active_turn_id: Option<&str>,
        delivered_pending_dispatches: &[(
            orbit_store::StoredPendingPromptDispatch,
            Vec<orbit_store::StoredTurnReplayTailRecord>,
        )],
        mut persisted_turn_step_seq: u64,
        mut persisted_turn_step_seqs: HashMap<String, u64>,
        persisted_historical_open_segments: HashMap<
            String,
            Vec<orbit_providers::driver::PersistedOpenSegment>,
        >,
        persisted_pending_permissions: Vec<orbit_providers::driver::PersistedPendingPermission>,
        raw_open_segments: Vec<orbit_store::StoredOpenStreamingSegment>,
        main_finalized_item_ids: &std::collections::HashSet<String>,
        persisted_in_flight_prompts: Vec<orbit_providers::driver::UncertainPromptDispatch>,
        settled_within_confirmed_cursor: std::collections::HashSet<String>,
        acked_reconciled_message_ids: Vec<String>,
        active_replay_checkpoints: &[orbit_store::StoredTurnReplayCheckpoint],
        extra_checkpoint_tails: &HashMap<String, Vec<orbit_store::StoredTurnReplayTailRecord>>,
        effective_boot_status: &AgentStatus,
        max_settled_shim_seq: u64,
        active_pending_dispatch_turn_ids: std::collections::HashSet<String>,
        shim_reattach_state: orbit_shim::ShimReattachState,
        extra_queried_dispatched: Vec<orbit_shim::DispatchedPromptRecord>,
        pre_audit: Option<PreBootReattachAudit>,
    ) -> anyhow::Result<HydratedDriverReattach> {
        let confirmed_turn_step_seqs_boot = persisted_turn_step_seqs.clone();
        let confirmed_cur_boot = confirmed_shim_after_seq
            .filter(|&c| c < u64::MAX)
            .unwrap_or(0);
        if reattach_existing_shim && !persisted_pending_permissions.is_empty() {
            self.hydrate_pending_permissions_from_store(Some(&summary.agent_id))
                .await;
        }

        if !acked_reconciled_message_ids.is_empty() {
            self.ack_shim_dispatched_best_effort(&summary.agent_id, acked_reconciled_message_ids)
                .await;
        }

        // R16-04 / R17-04 / R17-05 / R18-04 / R19-03: Merge open streaming assistant segments
        // across main SQLite timeline + verified `.jsonl` recovery logs + cursor-confirmed SQLite
        // `pending_turn_replay_tail` strictly for the active turn.
        // - Modern sequenced records (`covered_through_shim_seq > 0`) use pure frame-sequence
        //   skipping (`frame_seq <= covered_through_shim_seq`) with ZERO string heuristics;
        // - Pre-R18 legacy unsequenced records (`has_legacy_unsequenced && covered_through_shim_seq
        //   == 0`): when the surviving shim ring still retains the turn's starting frame
        //   (`earliest_buffered_seq <= turn_dispatched_after_seq + 1`), rebuild cleanly from the
        //   verifiable ring boundary (`turn_dispatched_after_seq`) by dropping unsequenced preloads
        //   and resetting `step_seq = 0`; when the ring already evicted early frames, preserve the
        //   legacy preload intact and append every frame `seq > confirmed_shim_cursor` verbatim
        //   WITHOUT any string-overlap/containment heuristics!
        let mut replay_shim_after_seq = confirmed_shim_after_seq;
        let (mut persisted_open_assistant_segments, mut open_segment_provenance) =
            if reattach_existing_shim && let Some(active_tid) = persisted_active_turn_id {
                let spill_dir = self.spill_dir();
                let (merged_open, provenance, merged_step) = merge_reattach_open_streaming_segments(
                    &spill_dir,
                    &summary.agent_id,
                    active_tid,
                    raw_open_segments,
                    main_finalized_item_ids,
                    persisted_turn_step_seq,
                    confirmed_shim_after_seq,
                    shim_generation_id,
                    delivered_pending_dispatches,
                    active_replay_checkpoints,
                    extra_checkpoint_tails,
                );
                persisted_turn_step_seq = merged_step;
                (merged_open, provenance)
            } else {
                (
                    raw_open_segments
                        .into_iter()
                        .map(|s| (s.item_id, s.text))
                        .collect(),
                    HashMap::new(),
                )
            };
        if reattach_existing_shim {
            let aid_amb = summary.agent_id.clone();
            let (pre_flagged_ambig, healed_notices) = self
                .try_store(
                    move |s| -> anyhow::Result<(
                        std::collections::HashSet<String>,
                        Vec<orbit_protocol::TimelineEvent>,
                    )> {
                        let flagged = s.list_ambiguous_legacy_segments(&aid_amb);
                        let notices = if flagged.is_empty() {
                            Vec::new()
                        } else {
                            // R22-06: Self-heal any pre-existing half-committed ambiguity marker
                            // whose `[reattach_legacy_reconcile_required]` Notice was missing.
                            s.ensure_ambiguous_legacy_reconcile_notices(&aid_amb)?
                        };
                        Ok((flagged, notices))
                    },
                )
                .await?;
            for ev in healed_notices {
                let _ = self.broadcast_tx.send(DaemonBroadcast::TimelineLive(ev));
            }
            if !pre_flagged_ambig.is_empty() {
                for (item_id, prov) in &mut open_segment_provenance {
                    if pre_flagged_ambig.contains(item_id) {
                        prov.ambiguous_ring_evicted_legacy = true;
                    }
                }
            }
        }
        if reattach_existing_shim
            && let Some(active_tid) = persisted_active_turn_id
            && open_segment_provenance.values().any(|p| {
                p.has_legacy_unsequenced
                    && p.covered_through_shim_seq == 0
                    && !p.ambiguous_ring_evicted_legacy
            })
            && shim_reattach_state.earliest_buffered_seq > 0
        {
            let active_rec = shim_reattach_state
                .dispatched_prompts
                .iter()
                .chain(extra_queried_dispatched.iter())
                .find(|r| r.turn_id.as_deref() == Some(active_tid));
            let confirmed_cur = confirmed_shim_after_seq
                .filter(|&c| c < u64::MAX)
                .unwrap_or(0);
            if let Some(rec) = active_rec
                && shim_reattach_state.earliest_buffered_seq
                    <= rec.dispatched_after_seq.saturating_add(1)
            {
                let cur_for_min = confirmed_shim_after_seq
                    .filter(|&c| c < u64::MAX)
                    .unwrap_or(u64::MAX);
                replay_shim_after_seq = Some(rec.dispatched_after_seq.min(cur_for_min));
                persisted_open_assistant_segments.clear();
                open_segment_provenance.clear();
                persisted_turn_step_seq = 0;
                persisted_turn_step_seqs.insert(active_tid.to_string(), 0);
            } else if confirmed_cur > 0
                && let Ok((peek_latest_seq, buffered_frames)) =
                    orbit_shim::ShimClient::peek_buffered_frames(shim_socket).await
                && peek_latest_seq > confirmed_cur
            {
                // R20-05 / R21-05: Turn start was evicted from the 256-frame ring buffer while an
                // open pre-R18 legacy segment lacks `(source_shim_seq, source_shim_gen)`. Prove
                // confirmation via ring-confirmed text, append-only suffix disjointness, or later
                // confirmed SQLite events; when ring-evicted history is genuinely unverifiable,
                // preserve ambiguity explicitly (never drop text by content equality or silently
                // publish a false single finalized reply).
                let lower_bound_seq = active_rec.map(|r| r.dispatched_after_seq).unwrap_or(0);
                let upper_bound_seq = shim_reattach_state
                    .dispatched_prompts
                    .iter()
                    .chain(extra_queried_dispatched.iter())
                    .filter(|r| {
                        r.turn_id.as_deref() != Some(active_tid)
                            && r.dispatched_after_seq > lower_bound_seq
                    })
                    .map(|r| r.dispatched_after_seq)
                    .min()
                    .unwrap_or(peek_latest_seq);
                let aid_rpc_r20 = summary.agent_id.clone();
                let sgen_rpc_r20 = shim_generation_id.to_string();
                let sinst_rpc_r20 = shim_reattach_state
                    .shim_instance_id
                    .as_deref()
                    .unwrap_or("")
                    .trim()
                    .to_string();
                let r20_rpc_bindings = self
                    .with_store(move |s| {
                        s.list_shim_rpc_bindings(&aid_rpc_r20, &sgen_rpc_r20, &sinst_rpc_r20)
                    })
                    .await
                    .unwrap_or_default();
                let r20_target_prompt_rpc = r20_rpc_bindings
                    .iter()
                    .find(|b| b.kind == "prompt" && b.turn_id == active_tid)
                    .map(|b| b.rpc_key.clone());
                let r20_non_prompt_rpcs: std::collections::HashSet<String> = r20_rpc_bindings
                    .iter()
                    .filter(|b| {
                        b.kind == "control"
                            || (b.kind == "prompt"
                                && !b.turn_id.is_empty()
                                && b.turn_id != active_tid)
                    })
                    .map(|b| b.rpc_key.clone())
                    .collect();
                for (item_id, legacy_text) in &persisted_open_assistant_segments {
                    let is_legacy = open_segment_provenance.get(item_id).is_some_and(|p| {
                        p.has_legacy_unsequenced
                            && p.covered_through_shim_seq == 0
                            && !p.ambiguous_ring_evicted_legacy
                    });
                    if !is_legacy {
                        continue;
                    }
                    let mut confirmed_ring_text = String::new();
                    let mut unconfirmed_chunks: Vec<(u64, String)> = Vec::new();
                    let mut hit_post_cursor_boundary = false;
                    for (seq, line) in &buffered_frames {
                        if *seq <= lower_bound_seq || *seq > upper_bound_seq {
                            continue;
                        }
                        match classify_segment_suffix_frame(
                            summary.provider,
                            line,
                            active_tid,
                            item_id,
                            r20_target_prompt_rpc.as_deref(),
                            &r20_non_prompt_rpcs,
                        ) {
                            SegmentSuffixFrameAction::Boundary => {
                                if *seq <= confirmed_cur {
                                    confirmed_ring_text.clear();
                                } else {
                                    // Any open pre-cursor/at-cursor segment ends at the first
                                    // post-cursor boundary; stop accumulating chunks so later
                                    // segments never mask it.
                                    hit_post_cursor_boundary = true;
                                }
                            }
                            SegmentSuffixFrameAction::Append(chunk) => {
                                if *seq <= confirmed_cur {
                                    confirmed_ring_text.push_str(&chunk);
                                } else if !hit_post_cursor_boundary {
                                    unconfirmed_chunks.push((*seq, chunk));
                                }
                            }
                            SegmentSuffixFrameAction::Ignore
                            | SegmentSuffixFrameAction::Unprovable => {}
                        }
                    }
                    if unconfirmed_chunks.is_empty() {
                        continue;
                    }
                    // R21-05 verifiable path 1: confirmed ring text (`<= confirmed_cur`)
                    // matches `legacy_text` -> provably confirmed before cursor; keep preload
                    // intact and append every post-cursor frame verbatim (R19-03 control).
                    if !confirmed_ring_text.is_empty() && *legacy_text == confirmed_ring_text {
                        if let Some(prov) = open_segment_provenance.get_mut(item_id) {
                            prov.covered_through_shim_seq = confirmed_cur;
                        }
                        continue;
                    }
                    // R21-05 verifiable path 2 (append-only suffix disjointness): if
                    // `legacy_text` does NOT end with ANY non-empty prefix of post-cursor
                    // `unconfirmed_chunks`, it is mathematically impossible for any
                    // post-cursor frame to already be folded into `legacy_text`.
                    let mut could_include_unconfirmed = false;
                    let mut acc_u = String::new();
                    for (_, chunk) in &unconfirmed_chunks {
                        acc_u.push_str(chunk);
                        if legacy_text.ends_with(&acc_u) {
                            could_include_unconfirmed = true;
                            break;
                        }
                        if acc_u.len() >= legacy_text.len() {
                            break;
                        }
                    }
                    if !could_include_unconfirmed {
                        continue;
                    }
                    // R21-05 verifiable path 3: SQLite has a confirmed same-generation event
                    // strictly AFTER this open row (`0 < source_shim_seq <= confirmed_cur`),
                    // proving `legacy_text` predates `confirmed_cur`.
                    let aid_chk = summary.agent_id.clone();
                    let iid_chk = item_id.clone();
                    let sgen_chk = shim_generation_id.to_string();
                    let predates_confirmed = self
                        .with_store(move |s| {
                            s.has_confirmed_event_after_open_segment(
                                &aid_chk,
                                &iid_chk,
                                &sgen_chk,
                                confirmed_cur,
                            )
                        })
                        .await
                        .unwrap_or(false);
                    if predates_confirmed {
                        continue;
                    }
                    // R21-05 unverifiable ring-evicted legacy ambiguity:
                    // Turn start was evicted from the 256-frame ring, legacy open segment
                    // lacks `(source_shim_gen, source_shim_seq)`, and no ring or SQLite fact
                    // can distinguish whether `legacy_text` came from an evicted early frame
                    // (R21-05 real repeat) vs. an unconfirmed post-cursor frame (R20-05).
                    // NEVER drop text by content equality AND NEVER silently concatenate into
                    // a false finalized answer! Preserve the original legacy segment untouched
                    // (`streaming: true`), record a durable reconciliation flag + warning
                    // Notice, and isolate post-cursor replay into `{item_id}__reconcile_replay`.
                    if let Some(prov) = open_segment_provenance.get_mut(item_id) {
                        prov.ambiguous_ring_evicted_legacy = true;
                    }
                    let aid_rec = summary.agent_id.clone();
                    let iid_rec = item_id.clone();
                    let tid_rec = active_tid.to_string();
                    let txt_rec = legacy_text.clone();
                    let earliest_rec = shim_reattach_state.earliest_buffered_seq;
                    // R22-06: Commit ambiguity flag + preserved open prefix + warning Notice
                    // in ONE atomic SQLite transaction and strictly propagate any error so a
                    // temporary Notice INSERT failure NEVER leaves a half-committed marker
                    // with zero reconciliation notices.
                    let committed_events = self
                        .try_store(
                            move |s| -> anyhow::Result<Vec<orbit_protocol::TimelineEvent>> {
                                let (preserved_ev, notice_ev) = s
                                    .commit_ambiguous_legacy_segment_atomic(
                                        &aid_rec,
                                        &iid_rec,
                                        Some(&tid_rec),
                                        &txt_rec,
                                        confirmed_cur,
                                        earliest_rec,
                                    )?;
                                let mut out = Vec::new();
                                if let Some(ev) = preserved_ev {
                                    out.push(ev);
                                }
                                if let Some(ev) = notice_ev {
                                    out.push(ev);
                                }
                                Ok(out)
                            },
                        )
                        .await?;
                    for ev in committed_events {
                        let _ = self.broadcast_tx.send(DaemonBroadcast::TimelineLive(ev));
                    }
                }
            }
        }
        // R27-01 / R27-03 / R28-01 / R28-02 / R28-04 / R29-01 / R29-02 / R29-03 / R29-04 / R29-06:
        // Hydrate persisted + newly inserted unrecovered frame gaps, register eligible full-evidence
        // turns into atomic `gap_rebuild_staging` (stripping truncated drafts so the provider
        // rebuilds cleanly from frame `confirmed_cur + 1`), and emit `[reattach_frame_gap_detected]`
        // notices strictly AFTER `record_unrecovered_turn_frame_gaps_atomic` committed above.
        let mut persisted_historical_open_segments = persisted_historical_open_segments;
        let (
            attr_spill_dir,
            attr_journal_prefix,
            persisted_attribution_journals,
            persisted_attribution_earliest_seq,
            persisted_attribution_dedup_through_seq,
            gap_incomplete_turns,
            required_frame_digests,
            has_reattach_frame_gap,
        ) = if let Some(audit) = pre_audit {
            let mut gap_incomplete_map: HashMap<String, (u64, u64)> = HashMap::new();
            let all_gaps_iter = audit
                .existing_db_gaps
                .iter()
                .chain(audit.newly_inserted_gaps.iter());
            self.slots.with_state_mut(&summary.agent_id, |st| {
                for g in all_gaps_iter {
                    st.failed_persist_turns.insert(g.turn_id.clone());
                    st.gap_incomplete_turns.insert(g.turn_id.clone());
                    gap_incomplete_map
                        .entry(g.turn_id.clone())
                        .and_modify(|(lo, hi)| {
                            *lo = (*lo).min(g.gap_start_seq);
                            *hi = (*hi).max(g.gap_end_seq);
                        })
                        .or_insert((g.gap_start_seq, g.gap_end_seq));
                }
                if !audit.conflict_blocked_turns.is_empty() {
                    st.conflict_blocked_turns = audit.conflict_blocked_turns.clone();
                }
            });
            if !audit.eligible_gap_rebuilds.is_empty() {
                // R30-02: NEVER zero out `persisted_turn_step_seq` or strip confirmed pre-watermark
                // open segments when rebuilding a multi-segment turn! Restore each rebuild turn's
                // step counter strictly from confirmed rows (`<= reconcile_after_shim_seq`) and
                // drop ONLY post-watermark (`> reconcile_after_shim_seq`) truncated draft segments!
                for (tid, rebuild_state) in &audit.eligible_gap_rebuilds {
                    let rec_after = rebuild_state.reconcile_after_shim_seq;
                    let mut confirmed_step = if rec_after == confirmed_cur_boot {
                        confirmed_turn_step_seqs_boot.get(tid).copied().unwrap_or(0)
                    } else {
                        let aid_st = summary.agent_id.clone();
                        let sgen_st = shim_generation_id.to_string();
                        let tid_st = tid.clone();
                        self.with_store(move |s| {
                            s.list_max_turn_segment_steps_through_cursor(
                                &aid_st, &sgen_st, rec_after,
                            )
                            .get(&tid_st)
                            .copied()
                            .unwrap_or(0)
                        })
                        .await
                        .unwrap_or(0)
                    };
                    if let Some(ref snap) = rebuild_state.confirmed_open_segment {
                        confirmed_step = confirmed_step.max(snap.segment_index);
                    }
                    persisted_turn_step_seqs.insert(tid.clone(), confirmed_step);
                    if persisted_active_turn_id == Some(tid.as_str()) {
                        persisted_turn_step_seq = confirmed_step;
                        persisted_open_assistant_segments.retain(|(item_id, _)| {
                            open_segment_provenance.get(item_id).is_some_and(|p| {
                                p.covered_through_shim_seq > 0
                                    && p.covered_through_shim_seq <= rec_after
                            })
                        });
                        open_segment_provenance.retain(|_, p| {
                            p.covered_through_shim_seq > 0
                                && p.covered_through_shim_seq <= rec_after
                        });
                        // R31-02: Restore any open streaming segment snapshot captured BEFORE
                        // post-gap frames mutated its SQLite row, so replay from `rec_after + 1`
                        // appends seamlessly onto the exact confirmed prefix & original `item_id`!
                        if let Some(ref snap) = rebuild_state.confirmed_open_segment {
                            persisted_open_assistant_segments
                                .retain(|(item_id, _)| item_id != &snap.item_id);
                            persisted_open_assistant_segments
                                .push((snap.item_id.clone(), snap.confirmed_text.clone()));
                            let cov = snap.confirmed_shim_seq.min(rec_after);
                            let first = if snap.first_source_shim_seq > 0 {
                                snap.first_source_shim_seq.min(cov.max(1))
                            } else {
                                cov
                            };
                            open_segment_provenance.insert(
                                snap.item_id.clone(),
                                orbit_providers::driver::OpenSegmentReattachProvenance {
                                    covered_through_shim_seq: cov,
                                    first_source_shim_seq: first,
                                    has_legacy_unsequenced: false,
                                    ambiguous_ring_evicted_legacy: false,
                                },
                            );
                        }
                    } else {
                        if let Some(hist_segs) = persisted_historical_open_segments.get_mut(tid) {
                            hist_segs.retain(|seg| {
                                seg.covered_through_shim_seq > 0
                                    && seg.covered_through_shim_seq <= rec_after
                            });
                            if hist_segs.is_empty() {
                                persisted_historical_open_segments.remove(tid);
                            }
                        }
                        if let Some(ref snap) = rebuild_state.confirmed_open_segment {
                            let entry = persisted_historical_open_segments
                                .entry(tid.clone())
                                .or_default();
                            entry.retain(|seg| seg.item_id != snap.item_id);
                            let cov = snap.confirmed_shim_seq.min(rec_after);
                            let first = if snap.first_source_shim_seq > 0 {
                                snap.first_source_shim_seq.min(cov.max(1))
                            } else {
                                cov
                            };
                            entry.push(orbit_providers::driver::PersistedOpenSegment {
                                item_id: snap.item_id.clone(),
                                text: snap.confirmed_text.clone(),
                                covered_through_shim_seq: cov,
                                first_source_shim_seq: first,
                            });
                        }
                    }
                }
                self.slots.with_state_mut(&summary.agent_id, |st| {
                    st.gap_rebuild_staging = audit.eligible_gap_rebuilds.clone();
                });
            }
            for g in &audit.newly_inserted_gaps {
                let aid_n = summary.agent_id.clone();
                let tid_n = g.turn_id.clone();
                let msg_n = format!(
                    "[reattach_frame_gap_detected] Missing/conflicting unconfirmed shim frames {}..={} ({}) for turn `{}`; retaining incomplete reply in pending recovery state instead of finalizing truncated text.",
                    g.gap_start_seq, g.gap_end_seq, g.reason, g.turn_id
                );
                if let Ok(ev) = self
                    .try_store(move |s| {
                        s.append_timeline_event(
                            &aid_n,
                            1,
                            Some(&tid_n),
                            TimelinePayload::Notice {
                                level: "warning".into(),
                                message: msg_n,
                            },
                        )
                    })
                    .await
                {
                    let _ = self.broadcast_tx.send(DaemonBroadcast::TimelineLive(ev));
                }
            }
            let has_gap_or_rebuild =
                audit.has_current_gen_unrecovered_gap || !audit.eligible_gap_rebuilds.is_empty();
            if !has_gap_or_rebuild {
                for stale_path in &audit.stale_covered_journal_paths {
                    let _ = tokio::fs::remove_file(stale_path).await;
                }
            }
            (
                audit.attr_spill_dir,
                audit.attr_journal_prefix,
                audit.persisted_attribution_journals,
                audit.persisted_attribution_earliest_seq,
                audit.persisted_attribution_dedup_through_seq,
                gap_incomplete_map,
                audit.required_frame_digests,
                has_gap_or_rebuild,
            )
        } else {
            let aid_gaps = summary.agent_id.clone();
            let existing_db_gaps = self
                .try_store(move |s| s.list_unrecovered_turn_frame_gaps(&aid_gaps))
                .await
                .unwrap_or_default();
            let mut gap_incomplete_map: HashMap<String, (u64, u64)> = HashMap::new();
            if !existing_db_gaps.is_empty() {
                self.slots.with_state_mut(&summary.agent_id, |st| {
                    for g in &existing_db_gaps {
                        st.failed_persist_turns.insert(g.turn_id.clone());
                        st.gap_incomplete_turns.insert(g.turn_id.clone());
                        gap_incomplete_map
                            .entry(g.turn_id.clone())
                            .and_modify(|(lo, hi)| {
                                *lo = (*lo).min(g.gap_start_seq);
                                *hi = (*hi).max(g.gap_end_seq);
                            })
                            .or_insert((g.gap_start_seq, g.gap_end_seq));
                    }
                });
            }
            let has_cur_gen_gap = existing_db_gaps.iter().any(|g| {
                g.shim_generation_id.is_empty() || g.shim_generation_id == shim_generation_id
            });
            let prefix = pending_attribution_journal_prefix(&summary.agent_id, shim_generation_id);
            let attr_spill_dir_fallback = self.spill_dir();
            let _ = orbit_shim::ensure_private_dir(&attr_spill_dir_fallback);
            (
                attr_spill_dir_fallback,
                prefix,
                Vec::new(),
                None,
                0,
                gap_incomplete_map,
                HashMap::new(),
                has_cur_gen_gap,
            )
        };
        let fallback_fresh_shim_generation_id = if reattach_existing_shim {
            Some(format!("sgen_{}", Uuid::new_v4().simple()))
        } else {
            None
        };
        let fallback_fresh_attribution_journal_prefix = fallback_fresh_shim_generation_id
            .as_deref()
            .map(|g| pending_attribution_journal_prefix(&summary.agent_id, g));
        let (persisted_rpc_bindings, persisted_pending_control_ops, persisted_rpc_id_watermark): (
            Vec<orbit_providers::driver::PersistedRpcBinding>,
            Vec<orbit_providers::driver::PersistedControlOpItem>,
            Option<i64>,
        ) = if reattach_existing_shim {
            let aid_rpc_boot = summary.agent_id.clone();
            let sgen_rpc_boot = shim_generation_id.to_string();
            let live_inst_boot = shim_reattach_state
                .shim_instance_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            self.with_store(move |s| {
                let sinst = live_inst_boot.unwrap_or_else(|| {
                    s.get_agent_shim_instance_id(&aid_rpc_boot)
                        .trim()
                        .to_string()
                });
                let bindings = s
                    .list_shim_rpc_bindings(&aid_rpc_boot, &sgen_rpc_boot, &sinst)
                    .into_iter()
                    .map(stored_rpc_binding_to_driver)
                    .collect();
                let pending_ops = s
                    .list_pending_shim_control_operations(&aid_rpc_boot, &sgen_rpc_boot, &sinst)
                    .into_iter()
                    .map(stored_control_op_to_driver)
                    .collect();
                let wm = s.get_shim_rpc_id_watermark(&aid_rpc_boot, &sgen_rpc_boot, &sinst);
                (bindings, pending_ops, wm)
            })
            .await
            .unwrap_or_default()
        } else {
            (Vec::new(), Vec::new(), None)
        };
        let rpc_binding_store = Some(orbit_providers::driver::RpcBindingStoreHandle::new(
            Arc::new(OrbitStoreRpcBindingAdapter {
                store: Arc::clone(&self.store),
                agent_id: summary.agent_id.clone(),
            }),
        ));
        let persisted_status_settled_at_boot = matches!(
            effective_boot_status,
            AgentStatus::Idle
                | AgentStatus::Closed
                | AgentStatus::Error { .. }
                | AgentStatus::Waiting { .. }
        );
        let persisted_reattach_state = orbit_providers::driver::ReattachPersistenceContext {
            settled_within_confirmed_cursor,
            extra_dispatched_prompts: extra_queried_dispatched,
            open_segment_provenance,
            persisted_turn_step_seqs,
            persisted_historical_open_segments,
            persisted_pending_permissions,
            in_flight_prompts: persisted_in_flight_prompts,
            shim_generation_id: shim_generation_id.to_string(),
            fallback_fresh_shim_generation_id: fallback_fresh_shim_generation_id.clone(),
            attribution_journal_dir: Some(attr_spill_dir),
            attribution_journal_prefix: Some(attr_journal_prefix),
            fallback_fresh_attribution_journal_prefix,
            persisted_attribution_journals,
            persisted_attribution_earliest_seq,
            persisted_attribution_dedup_through_seq,
            gap_incomplete_turns,
            required_frame_digests,
            offline_replay_shim: None,
            persisted_rpc_bindings,
            persisted_pending_control_ops,
            persisted_rpc_id_watermark,
            rpc_binding_store,
            persisted_status_settled_at_boot,
            max_settled_shim_seq,
            active_pending_dispatch_turn_ids,
        };

        Ok(HydratedDriverReattach {
            persisted_reattach_state,
            persisted_open_assistant_segments,
            persisted_turn_step_seq,
            replay_shim_after_seq,
            has_reattach_frame_gap,
            fallback_fresh_shim_generation_id,
        })
    }

    fn spawn_ingest_loop(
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
                                            ctx.ingest_sequenced_event(
                                                *prev,
                                                flushed_source_seq.max(flushed_shim_seq),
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
                                        ctx.ingest_sequenced_event(
                                            *current,
                                            current_source_seq.max(after_current_shim_seq),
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
                                if let Some(pending) = maybe_pending
                                    && ctx.mgr.current_generation(&ctx.ag_id).await == expected_gen
                                {
                                    ctx.ingest_pending_tail_event(
                                        pending,
                                        pending_src_seq.max(pending_seq),
                                        "final buffered driver event on EOF",
                                    )
                                    .await;
                                }
                                if pending_seq > 0 {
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
                            ctx.ingest_pending_tail_event(
                                pending,
                                pending_src_seq.max(pending_seq),
                                "coalesced streaming event",
                            )
                            .await;
                            ctx.ingest_progress.fetch_add(1, Ordering::Release);
                            if pending_seq > 0 {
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

    pub(super) async fn advance_spill_checkpoint_if_needed(
        &self,
        agent_id: &str,
        spill_checkpoint: Option<&SpillReplayCheckpointArg>,
    ) -> anyhow::Result<()> {
        let Some(cp) = spill_checkpoint else {
            return Ok(());
        };
        let aid = agent_id.to_string();
        let mid = cp.message_id.clone();
        let tid = cp.turn_id.clone();
        let spill_index = cp.spill_index;
        let next_byte_offset = cp.next_byte_offset;
        self.try_store(move |s| {
            s.upsert_turn_replay_checkpoint(&aid, &mid, &tid, spill_index, next_byte_offset)
        })
        .await
    }
}
