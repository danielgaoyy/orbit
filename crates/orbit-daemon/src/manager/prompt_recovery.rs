//! Reconcile pending dispatches using exit ledgers and preserved shim frames.

use super::*;

/// Classification of any prior `pending_prompt_dispatches` state under the strict delivery
/// evidence contract (R8-01 / N8-01 / R9-01 / R10-01).
pub(super) enum DeadShimRecoveryOutcome {
    OriginalShimStillAlive,
    ProvablyFailedUnsent,
    RecoveredOfflineAndCommitted { dispatched_after_seq: Option<u64> },
    StillUncertain(String),
}

impl AgentOrchestrator {
    /// Reconciles an unverified `'prepared'` row whose original physical shim (`row.shim_generation_id`
    /// / `row.shim_instance_id`) is not currently live (R27-03):
    /// - If the socket still actively responds `Unknown` (fault still injected!), refuses to bypass
    ///   it and returns `StillUncertain`;
    /// - If the original physical shim is STILL ALIVE (`shim_instance_id == row.shim_instance_id`),
    ///   returns `OriginalShimStillAlive` so callers reattach to it normally;
    /// - If the original physical shim is CONFIRMED DEAD AND we have BOTH its verified
    ///   `ShimExitLedgerSnapshot` proving `Delivered { dispatched_after_seq: Some(dseq) }` AND any
    ///   unconfirmed preserved attribution journal frames covering `(confirmed_cursor + 1)..=latest_seq`,
    ///   replays the preserved frames locally through the exact provider actor (0 child processes
    ///   spawned, 0 duplicate deliveries!), commits `UserPrompt` + original reply in chronological
    ///   order, cleans up the journal + exit ledger, and returns `RecoveredOfflineAndCommitted`;
    /// - If delivery remains ambiguous (missing/unverified exit ledger or missing frame range),
    ///   keeps `'prepared'` + preserved journals intact and returns `StillUncertain` (0 duplicate
    ///   sends to any second ACP process!).
    pub(super) fn try_recover_dead_shim_pending_prompt_dispatch<'a>(
        self: &'a Arc<Self>,
        agent_id: &'a str,
        row: &'a orbit_store::StoredPendingPromptDispatch,
        another_driver_live: bool,
        commit_phase_c: bool,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = anyhow::Result<DeadShimRecoveryOutcome>> + Send + 'a>,
    > {
        Box::pin(async move {
            let row_gen = row.shim_generation_id.trim();
            let row_inst = row.shim_instance_id.trim();
            let spill_dir = self.spill_dir();
            // R28-04: Resolve authoritative physical `shim_instance_id` from SQLite BEFORE
            // filtering journals so a missing/empty `shim_instance_id` journal header can NEVER
            // bypass physical identity verification when an authoritative instance ID is known!
            let db_same_gen_inst = if !row_inst.is_empty() {
                row_inst.to_string()
            } else {
                let aid_i = agent_id.to_string();
                let rgen_i = row_gen.to_string();
                self.try_store(move |s| -> anyhow::Result<String> {
                    let (_, cur_gen) = s.ensure_agent_shim_generation(&aid_i, "")?;
                    if !rgen_i.is_empty() && cur_gen == rgen_i {
                        Ok(s.get_agent_shim_instance_id(&aid_i))
                    } else {
                        Ok(String::new())
                    }
                })
                .await
                .unwrap_or_default()
            };
            let raw_journals: Vec<orbit_providers::driver::InspectedAttributionJournal> =
                if !row_gen.is_empty() {
                    let prefix = pending_attribution_journal_prefix(agent_id, row_gen);
                    orbit_providers::driver::list_attribution_journals(&spill_dir, &prefix)
                        .into_iter()
                        .filter(|j| {
                            j.header.agent_id == agent_id && j.header.shim_generation_id == row_gen
                        })
                        .collect()
                } else {
                    Vec::new()
                };
            let effective_inst_id = if !db_same_gen_inst.trim().is_empty() {
                db_same_gen_inst.trim().to_string()
            } else {
                raw_journals
                    .iter()
                    .find_map(|j| j.header.shim_instance_id.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("")
                    .to_string()
            };
            // R28-04: Whenever `effective_inst_id` is non-empty, REQUIRE every accepted journal to
            // carry an identical NON-EMPTY `header.shim_instance_id`!
            let journals: Vec<orbit_providers::driver::InspectedAttributionJournal> = raw_journals
                .into_iter()
                .filter(|j| {
                    let j_inst = j
                        .header
                        .shim_instance_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty());
                    if !effective_inst_id.is_empty() {
                        j_inst == Some(effective_inst_id.as_str())
                    } else {
                        j_inst.is_none()
                    }
                })
                .collect();
            let preserved_frame_count: usize = journals.iter().map(|j| j.frame_count).sum();

            let sock_opt = self.shim_socket_path("a", agent_id).ok();
            if !another_driver_live
                && let Some(ref sock) = sock_opt
                && sock.exists()
            {
                // Probe live socket first: NEVER bypass an active `Unknown` fault or abandon a still-
                // living original physical shim!
                if let Ok(Ok(wres)) = tokio::time::timeout(
                    Duration::from_millis(600),
                    orbit_shim::ShimClient::query_write_status(
                        sock,
                        std::slice::from_ref(&row.message_id),
                    ),
                )
                .await
                    && wres.supported
                {
                    let resp_inst = wres
                        .shim_instance_id
                        .as_deref()
                        .map(str::trim)
                        .unwrap_or("");
                    let status = wres
                        .entries
                        .iter()
                        .find(|e| e.idempotency_key == row.message_id)
                        .map(|e| &e.status);
                    if matches!(status, Some(orbit_shim::ShimWriteStatus::Unknown)) {
                        return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                            "write ledger query returned Unknown; preserved {preserved_frame_count} frame(s) on disk"
                        )));
                    }
                    if !effective_inst_id.is_empty() && resp_inst == effective_inst_id {
                        return Ok(DeadShimRecoveryOutcome::OriginalShimStillAlive);
                    }
                    if effective_inst_id.is_empty() && !resp_inst.is_empty() {
                        return Ok(DeadShimRecoveryOutcome::OriginalShimStillAlive);
                    }
                } else if effective_inst_id.is_empty()
                    && (probe_existing_shim(sock).await || orbit_shim::is_recorded_shim_alive(sock))
                {
                    return Ok(DeadShimRecoveryOutcome::OriginalShimStillAlive);
                }
            }

            if effective_inst_id.is_empty() {
                return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                    "missing physical shim_instance_id for old generation `{row_gen}`; preserved {preserved_frame_count} frame(s) on disk"
                )));
            }

            // Collect candidate exit-ledger paths (written strictly after original child exit).
            let mut ledger_paths: Vec<PathBuf> = Vec::new();
            for j in &journals {
                if let Some(ref p) = j.header.exit_ledger_path {
                    let pb = PathBuf::from(p);
                    if !ledger_paths.contains(&pb) {
                        ledger_paths.push(pb);
                    }
                }
            }
            let home_ledger =
                orbit_shim::exit_ledger_file_path(&self.home_dir.join("shims"), &effective_inst_id);
            if !ledger_paths.contains(&home_ledger) {
                ledger_paths.push(home_ledger);
            }
            if let Some(parent) = sock_opt.as_ref().and_then(|s| s.parent()) {
                let sock_ledger = orbit_shim::exit_ledger_file_path(parent, &effective_inst_id);
                if !ledger_paths.contains(&sock_ledger) {
                    ledger_paths.push(sock_ledger);
                }
            }

            let mut verified_ledger: Option<(PathBuf, orbit_shim::ShimExitLedgerSnapshot)> = None;
            for lp in &ledger_paths {
                if let Some(snap) = orbit_shim::read_verified_exit_ledger(lp, &effective_inst_id) {
                    verified_ledger = Some((lp.clone(), snap));
                    break;
                }
            }
            let Some((_matched_ledger_path, exit_snap)) = verified_ledger else {
                return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                    "original shim `{effective_inst_id}` exited without an authoritative exit ledger; preserved {preserved_frame_count} frame(s) on disk"
                )));
            };

            let write_status = exit_snap
                .write_entries
                .iter()
                .find(|e| e.idempotency_key == row.message_id)
                .map(|e| e.status.clone())
                .or_else(|| {
                    exit_snap
                        .dispatched_prompts
                        .iter()
                        .find(|r| r.message_id == row.message_id)
                        .map(|r| orbit_shim::ShimWriteStatus::Delivered {
                            meta: None,
                            dispatched_after_seq: Some(r.dispatched_after_seq),
                            dispatched_completed_after_seq: None,
                        })
                });

            match write_status {
                Some(orbit_shim::ShimWriteStatus::Failed { .. }) => {
                    let has_frames_after_prep = journals
                        .iter()
                        .any(|j| j.max_seq.is_some_and(|ms| ms > row.prepared_at_shim_seq));
                    if !has_frames_after_prep
                        && self
                            .cancel_pending_prompt_dispatch_if_not_deferred(
                                agent_id,
                                &row.message_id,
                                &row.turn_id,
                            )
                            .await
                    {
                        for lp in &ledger_paths {
                            orbit_shim::remove_exit_ledger(lp);
                        }
                        return Ok(DeadShimRecoveryOutcome::ProvablyFailedUnsent);
                    }
                    Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                        "original shim `{effective_inst_id}` failed write but preserved frames remain"
                    )))
                }
                Some(orbit_shim::ShimWriteStatus::Delivered {
                    dispatched_after_seq: Some(dseq),
                    ..
                }) => {
                    // Determine the true confirmed cursor for `row_gen`.
                    let aid_cur = agent_id.to_string();
                    let rgen_cur = row_gen.to_string();
                    let rtid_cur = row.turn_id.clone();
                    let row_prep = row.prepared_at_shim_seq;
                    let (
                        summary,
                        resume_ref,
                        confirmed_cursor,
                        prior_settled_tid,
                        same_active_gen,
                        persisted_conflict_gaps,
                    ) = self
                        .try_store(move |s| -> anyhow::Result<_> {
                            let summary = s
                                .get_agent(&aid_cur)?
                                .ok_or_else(|| anyhow::anyhow!("agent `{aid_cur}` not found"))?;
                            let resume_ref = s.get_persistence_ref(&aid_cur)?;
                            let (cur_opt, cur_gen) =
                                s.ensure_agent_shim_generation(&aid_cur, "")?;
                            let same_gen = !rgen_cur.is_empty() && cur_gen == rgen_cur;
                            let confirmed = if same_gen {
                                cur_opt.unwrap_or(row_prep)
                            } else {
                                row_prep
                            };
                            let mut excl = std::collections::HashSet::new();
                            excl.insert(rtid_cur.clone());
                            let prior_tid = s.latest_committed_turn_id_excluding(&aid_cur, &excl);
                            let conflict_gaps: Vec<orbit_store::StoredTurnFrameGap> = s
                                .list_unrecovered_turn_frame_gaps(&aid_cur)
                                .unwrap_or_default()
                                .into_iter()
                                .filter(|g| g.turn_id == rtid_cur && g.is_conflict_gap())
                                .collect();
                            Ok((
                                summary,
                                resume_ref,
                                confirmed,
                                prior_tid,
                                same_gen,
                                conflict_gaps,
                            ))
                        })
                        .await?;

                    // R28-03 / N28-01 / R30-01 Pass 1 (O(k)-RAM streaming integrity verification):
                    // BEFORE promoting `'prepared'` to `'delivered'` or removing any recovery
                    // evidence, stream all verified journals via
                    // `verify_attribution_journals_full_range_with_digests` to verify EVERY integer
                    // sequence number in `(confirmed_cursor + 1)..=exit_snap.latest_seq` has zero
                    // head/internal/tail holes, zero conflicting duplicates, zero out-of-bounds
                    // frames, AND satisfies any persisted conflict frame digests (`R30-01`).
                    let mut preserved_uncertain: Vec<
                        orbit_providers::driver::UncertainPromptDispatch,
                    > = Vec::new();
                    let mut journal_paths: Vec<PathBuf> = Vec::with_capacity(journals.len());
                    for j in &journals {
                        if j.has_conflict {
                            return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                                "original shim `{effective_inst_id}` journal `{}` contains conflicting frames at seq {:?}",
                                j.path.display(),
                                j.conflict_seq
                            )));
                        }
                        if let Some(ref ep) = j.exit_preserved {
                            for u in &ep.uncertain_prompts {
                                if !preserved_uncertain.iter().any(|x| x.turn_id == u.turn_id) {
                                    preserved_uncertain.push(u.clone());
                                }
                            }
                        }
                        journal_paths.push(j.path.clone());
                    }

                    let offline_probe_seqs: std::collections::HashSet<u64> =
                        persisted_conflict_gaps
                            .iter()
                            .filter(|g| {
                                g.shim_generation_id == row_gen
                                    && g.shim_instance_id.trim() == effective_inst_id
                            })
                            .map(|g| g.gap_start_seq)
                            .collect();

                    // R29-05 / R30-01: Run Pass-1 verification unconditionally whenever either
                    // frames are required (`exit_snap.latest_seq > confirmed_cursor`) OR any
                    // matched journals exist, strictly enforcing `frame_seq <= exit_snap.latest_seq`
                    // and persisted conflict digest constraints!
                    let (expected_stream_frames, offline_observed_digests) = if exit_snap.latest_seq
                        > confirmed_cursor
                        || !journal_paths.is_empty()
                    {
                        let verify_paths = journal_paths.clone();
                        let from_s = confirmed_cursor.saturating_add(1);
                        let through_s = exit_snap.latest_seq;
                        let probes = offline_probe_seqs.clone();
                        match tokio::task::spawn_blocking(move || {
                                orbit_providers::driver::verify_attribution_journals_full_range_with_digests(
                                    &verify_paths,
                                    from_s,
                                    through_s,
                                    &probes,
                                )
                            })
                            .await
                            {
                                Ok(Ok(res)) => res,
                                Ok(Err(err)) => {
                                    return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                                        "original shim `{effective_inst_id}` confirmed Delivered (after_seq={dseq}) but offline journal verification failed: {err}"
                                    )));
                                }
                                Err(err) => {
                                    return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                                        "original shim `{effective_inst_id}` offline journal verification task failed: {err}"
                                    )));
                                }
                            }
                    } else {
                        (0, HashMap::new())
                    };
                    for cg in &persisted_conflict_gaps {
                        if cg.shim_generation_id == row_gen
                            && cg.shim_instance_id.trim() == effective_inst_id
                        {
                            let ok = offline_observed_digests
                                .get(&cg.gap_start_seq)
                                .is_some_and(|hex| cg.digest_satisfies(hex, false));
                            if !ok {
                                return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                                    "original shim `{effective_inst_id}` offline journal failed persisted conflict digest check at seq {}",
                                    cg.gap_start_seq
                                )));
                            }
                        }
                    }

                    // Ensure `row` itself is present in `preserved_uncertain`.
                    if !preserved_uncertain
                        .iter()
                        .any(|u| u.message_id.as_deref() == Some(row.message_id.as_str()))
                    {
                        preserved_uncertain.push(
                            orbit_providers::driver::UncertainPromptDispatch {
                                turn_id: row.turn_id.clone(),
                                message_id: Some(row.message_id.clone()),
                                prompt: row.visible_text.clone(),
                                message_ids: Vec::new(),
                                rpc_key: None,
                                rpc_u64: None,
                                is_mid_turn_inject: false,
                                codex_next_had_plan_collab: false,
                            },
                        );
                    }

                    // Pass 2 (O(k)-RAM streaming replay): ONLY after Pass 1 confirmed 100%
                    // contiguous, conflict-free coverage do we promote to `'delivered'` and stream
                    // frames through the exact read-only provider actor via bounded channel (cap 64)
                    // without ever materializing all frames in RAM!
                    let aid_del = agent_id.to_string();
                    let mid_del = row.message_id.clone();
                    let tid_del = row.turn_id.clone();
                    self.try_store(move |s| -> anyhow::Result<()> {
                        s.mark_pending_prompt_dispatch_delivered(&aid_del, &mid_del)?;
                        let _ = s.mark_driver_deferred_prompt_activated(
                            &aid_del,
                            Some(&mid_del),
                            &tid_del,
                        );
                        Ok(())
                    })
                    .await?;
                    {
                        let mut delivered_row = row.clone();
                        delivered_row.state = "delivered".to_string();
                        let mut tracker = self.unfinalized_prompts.write().await;
                        tracker.hydrate_reattached_turn(
                            agent_id,
                            None,
                            prior_settled_tid.as_deref(),
                            &[(delivered_row, Vec::new())],
                            &spill_dir,
                        );
                    }

                    let saved_live_turn_for_other_driver = if another_driver_live {
                        self.unfinalized_prompts
                            .read()
                            .await
                            .current_live_turn_by_agent
                            .get(agent_id)
                            .cloned()
                    } else {
                        None
                    };
                    let mut highest_boundary = confirmed_cursor;
                    let mut saw_offline_exit = false;
                    if expected_stream_frames > 0 {
                        let (offline_client, frame_feeder_tx) =
                            orbit_shim::ShimClient::from_offline_replay_stream(
                                confirmed_cursor.saturating_add(1),
                                exit_snap.latest_seq,
                                exit_snap.dispatched_prompts.clone(),
                                exit_snap.write_entries.clone(),
                                Some(effective_inst_id.clone()),
                            );
                        let feed_paths = journal_paths.clone();
                        let feed_exit_code = exit_snap.exit_code;
                        let feed_exit_seq_cap = exit_snap.latest_seq;
                        let feed_handle = tokio::task::spawn_blocking(
                            move || -> Result<(), String> {
                                // R29-05: Pass 2 strictly enforces the exact same authoritative
                                // upper watermark `exit_snap.latest_seq` as Pass 1!
                                let mut stream =
                                    orbit_providers::driver::AttributionJournalKWayStream::open_bounded(
                                        &feed_paths,
                                        confirmed_cursor,
                                        Some(feed_exit_seq_cap),
                                    )?;
                                let mut saw_exited_frame = false;
                                while let orbit_providers::driver::ReplayPopOutcome::Frame(frame) =
                                    stream.next_frame()?
                                {
                                    if let Some(fseq) = frame.seq()
                                        && fseq > feed_exit_seq_cap
                                    {
                                        return Err(format!(
                                            "out-of-bounds frame seq {fseq} exceeds authoritative exit watermark {feed_exit_seq_cap}"
                                        ));
                                    }
                                    if matches!(frame, orbit_shim::ShimFrame::Exited { .. }) {
                                        saw_exited_frame = true;
                                    }
                                    if frame_feeder_tx.blocking_send(frame).is_err() {
                                        return Ok(());
                                    }
                                }
                                if !saw_exited_frame {
                                    let _ = frame_feeder_tx.blocking_send(
                                        orbit_shim::ShimFrame::Exited {
                                            code: feed_exit_code,
                                        },
                                    );
                                }
                                Ok(())
                            },
                        );
                        let acp_spec = if summary.provider == ProviderKind::Acp {
                            summary.acp_agent_id.as_deref().and_then(|id| {
                                orbit_providers::get_acp_agent_spec(&self.home_dir, id)
                            })
                        } else {
                            None
                        };
                        let offline_gen = self.current_generation(agent_id).await;
                        let aid_off_rpc = summary.agent_id.clone();
                        let sgen_off_rpc = row.shim_generation_id.clone();
                        let sinst_off_rpc = row.shim_instance_id.clone();
                        let (
                            offline_rpc_bindings,
                            offline_pending_control_ops,
                            offline_rpc_watermark,
                        ): (
                            Vec<orbit_providers::driver::PersistedRpcBinding>,
                            Vec<orbit_providers::driver::PersistedControlOpItem>,
                            Option<i64>,
                        ) = self
                            .with_store(move |s| {
                                let bindings = s
                                    .list_shim_rpc_bindings(
                                        &aid_off_rpc,
                                        &sgen_off_rpc,
                                        &sinst_off_rpc,
                                    )
                                    .into_iter()
                                    .map(stored_rpc_binding_to_driver)
                                    .collect();
                                let pending_ops = s
                                    .list_pending_shim_control_operations(
                                        &aid_off_rpc,
                                        &sgen_off_rpc,
                                        &sinst_off_rpc,
                                    )
                                    .into_iter()
                                    .map(stored_control_op_to_driver)
                                    .collect();
                                let wm = s.get_shim_rpc_id_watermark(
                                    &aid_off_rpc,
                                    &sgen_off_rpc,
                                    &sinst_off_rpc,
                                );
                                (bindings, pending_ops, wm)
                            })
                            .await
                            .unwrap_or_default();
                        let offline_rpc_store =
                            Some(orbit_providers::driver::RpcBindingStoreHandle::new(
                                Arc::new(OrbitStoreRpcBindingAdapter {
                                    store: Arc::clone(&self.store),
                                    agent_id: summary.agent_id.clone(),
                                }),
                            ));
                        let dummy_sock = self
                            .home_dir
                            .join("shims")
                            .join(format!("offline_replay_{}.sock", Uuid::new_v4().simple()));
                        let mut handle = Box::pin(spawn_provider_session(SessionLaunchConfig {
                            sandbox: None,
                            egress_proxy_url: None,
                            agent_id: summary.agent_id.clone(),
                            provider: summary.provider,
                            executable: PathBuf::from("true"),
                            orbit_exe: self.effective_orbit_exe(),
                            shim_socket: dummy_sock,
                            runtime_dir: self.claude_runtime_dir(),
                            cwd: PathBuf::from(&summary.cwd),
                            extra_dirs: Vec::new(),
                            attachments_dir: None,
                            model: summary.model.clone(),
                            effort: summary.effort,
                            fast_mode: summary.fast_mode,
                            mode: summary.mode.clone(),
                            resume_session_id: resume_ref.or_else(|| Some("offline_replay".into())),
                            fork_from_session_id: None,
                            native_fork_only: false,
                            mcp_spec: None,
                            system_prompt_append: None,
                            extra_env: HashMap::new(),
                            reattach_existing_shim: true,
                            shim_after_seq: Some(confirmed_cursor),
                            shim_seq_tracker: Arc::new(AtomicU64::new(confirmed_cursor)),
                            persisted_active_turn_id: None,
                            persisted_turn_step_seq: 0,
                            persisted_open_assistant_segments: Vec::new(),
                            persisted_deferred_prompts: Vec::new(),
                            persisted_settled_turn_ids: std::collections::HashSet::new(),
                            persisted_reattach_state:
                                orbit_providers::driver::ReattachPersistenceContext {
                                    extra_dispatched_prompts: exit_snap.dispatched_prompts,
                                    in_flight_prompts: preserved_uncertain,
                                    shim_generation_id: row.shim_generation_id.clone(),
                                    offline_replay_shim: Some(
                                        orbit_providers::driver::OfflineReplayShimSlot::new(
                                            offline_client,
                                        ),
                                    ),
                                    persisted_rpc_bindings: offline_rpc_bindings,
                                    persisted_pending_control_ops: offline_pending_control_ops,
                                    persisted_rpc_id_watermark: offline_rpc_watermark,
                                    rpc_binding_store: offline_rpc_store,
                                    ..Default::default()
                                },
                            fallback_handoff_context: None,
                            persisted_running_bg_tasks: Vec::new(),
                            persisted_bg_wait: false,
                            persisted_initializing: false,
                            acp_agent_id: summary.acp_agent_id.clone(),
                            acp_spec,
                        }))
                        .await
                        .map_err(|e| {
                            anyhow::anyhow!("offline exit-journal replay boot failed: {e}")
                        })?;

                        let mut stream_buf = StreamingEventBuffer::default();
                        let mut cur_fseq = confirmed_cursor;
                        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
                        while tokio::time::Instant::now() < deadline {
                            let rem =
                                deadline.saturating_duration_since(tokio::time::Instant::now());
                            match tokio::time::timeout(rem, handle.evt_rx.recv()).await {
                                Ok(Some(evt)) => {
                                    let is_exit = matches!(evt, DriverEvent::Exited { .. });
                                    if is_exit {
                                        saw_offline_exit = true;
                                    }
                                    match stream_buf.push(evt, cur_fseq) {
                                        StreamPushOutcome::ShimBegin(s) => cur_fseq = s,
                                        StreamPushOutcome::Buffered => {}
                                        StreamPushOutcome::ShimBoundary(s) => {
                                            cur_fseq = cur_fseq.max(s);
                                            highest_boundary = highest_boundary.max(s);
                                            let to_mirror = {
                                                let mut tr = self.unfinalized_prompts.write().await;
                                                tr.stamp_unstamped_shim_frame(
                                                    &spill_dir, agent_id, s, row_gen,
                                                )
                                            };
                                            for (mid_fb, tid_fb, req_count, recs) in to_mirror {
                                                let aid_fb = agent_id.to_string();
                                                let _ = self
                                                    .try_store(move |st| {
                                                        st.persist_turn_replay_tail_fallback(
                                                            &aid_fb, &mid_fb, &tid_fb, req_count,
                                                            &recs,
                                                        )
                                                    })
                                                    .await;
                                            }
                                        }
                                        StreamPushOutcome::PassThrough {
                                            current,
                                            current_source_seq,
                                        } => {
                                            let _ = Box::pin(
                                                self.ingest_driver_event_checked_with_shim_source(
                                                    agent_id,
                                                    offline_gen,
                                                    *current,
                                                    current_source_seq,
                                                    row_gen,
                                                ),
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
                                            if let Some(prev) = flushed {
                                                let skip_prev =
                                                    matches!(*prev, DriverEvent::Exited { .. })
                                                        || (another_driver_live
                                                            && matches!(
                                                                *prev,
                                                                DriverEvent::StatusChanged(_)
                                                            ));
                                                if !skip_prev {
                                                    let prev_src = if flushed_source_seq > 0 {
                                                        flushed_source_seq
                                                    } else {
                                                        flushed_shim_seq
                                                    };
                                                    let _ = Box::pin(
                                                    self.ingest_driver_event_checked_with_shim_source(
                                                        agent_id,
                                                        offline_gen,
                                                        *prev,
                                                        prev_src,
                                                        row_gen,
                                                    ),
                                                )
                                                .await;
                                                    highest_boundary =
                                                        highest_boundary.max(flushed_shim_seq);
                                                }
                                            }
                                            let skip_curr =
                                                matches!(*current, DriverEvent::Exited { .. })
                                                    || (another_driver_live
                                                        && matches!(
                                                            *current,
                                                            DriverEvent::StatusChanged(_)
                                                        ));
                                            if !skip_curr {
                                                let curr_src = if current_source_seq > 0 {
                                                    current_source_seq
                                                } else {
                                                    after_current_shim_seq
                                                };
                                                let _ = Box::pin(
                                                self.ingest_driver_event_checked_with_shim_source(
                                                    agent_id,
                                                    offline_gen,
                                                    *current,
                                                    curr_src,
                                                    row_gen,
                                                ),
                                            )
                                            .await;
                                                highest_boundary =
                                                    highest_boundary.max(after_current_shim_seq);
                                            }
                                        }
                                    }
                                    if is_exit {
                                        break;
                                    }
                                }
                                Ok(None) | Err(_) => break,
                            }
                        }
                        let (maybe_pending, pseq, psrc) = stream_buf.take();
                        if let Some(pending) = maybe_pending {
                            let skip_pending = matches!(pending, DriverEvent::Exited { .. })
                                || (another_driver_live
                                    && matches!(pending, DriverEvent::StatusChanged(_)));
                            if !skip_pending {
                                let eff_src = if psrc > 0 { psrc } else { pseq };
                                let _ =
                                    Box::pin(self.ingest_driver_event_checked_with_shim_source(
                                        agent_id,
                                        offline_gen,
                                        pending,
                                        eff_src,
                                        row_gen,
                                    ))
                                    .await;
                                highest_boundary = highest_boundary.max(pseq);
                            }
                        }
                        let _ = handle.cmd_tx.send(DriverCommand::Shutdown).await;
                        if let Ok(Err(feed_err)) = feed_handle.await {
                            anyhow::bail!(
                                "offline exit-journal stream failed during replay: {feed_err}"
                            );
                        }
                        if highest_boundary > exit_snap.latest_seq {
                            anyhow::bail!(
                                "offline exit-journal replay boundary {highest_boundary} exceeded authoritative exit watermark {}",
                                exit_snap.latest_seq
                            );
                        }
                    }
                    if another_driver_live {
                        let mut tr = self.unfinalized_prompts.write().await;
                        if let Some(saved_tid) = saved_live_turn_for_other_driver {
                            tr.current_live_turn_by_agent
                                .insert(agent_id.to_string(), saved_tid);
                        }
                    }

                    if commit_phase_c {
                        // Phase C: commit `UserPrompt(D)` FIRST, then drain D's buffered reply events,
                        // then finalize C3 in exact chronological order!
                        let aid_c1 = agent_id.to_string();
                        let tid_c1 = row.turn_id.clone();
                        let mid_c1 = row.message_id.clone();
                        let vis_c1 = row.visible_text.clone();
                        let badges_c1 = row.badges.clone();
                        let tree_c1 = row.tree_oid.clone();
                        let (saved_up, updated_ag) = self
                            .try_store(move |s| -> anyhow::Result<_> {
                                let up_ev = s.append_timeline_event(
                                    &aid_c1,
                                    1,
                                    Some(&tid_c1),
                                    TimelinePayload::UserPrompt {
                                        message_id: mid_c1,
                                        text: vis_c1,
                                        badges: badges_c1,
                                    },
                                )?;
                                if let Some(ref tree) = tree_c1 {
                                    let _ = s.save_turn_checkpoint(
                                        &aid_c1,
                                        up_ev.seq,
                                        Some(&tid_c1),
                                        tree,
                                    );
                                }
                                let _ = s.mark_agent_read_seq(&aid_c1, Some(up_ev.seq));
                                let ag_opt = s.get_agent(&aid_c1).ok().flatten();
                                Ok((up_ev, ag_opt))
                            })
                            .await?;
                        let _ = self
                            .broadcast_tx
                            .send(DaemonBroadcast::TimelineLive(saved_up.into()));
                        if let Some(ag_upd) = updated_ag {
                            let _ = self
                                .broadcast_tx
                                .send(DaemonBroadcast::AgentUpdated(ag_upd));
                        }
                        let files_to_delete = self
                            .drain_buffered_events_strict(agent_id, &row.message_id)
                            .await?;
                        let _ = self
                            .finalize_prompt_phase_c3(
                                agent_id,
                                None,
                                &row.message_id,
                                &row.turn_id,
                                files_to_delete,
                                None,
                            )
                            .await?;
                        // After draining D's buffered `Idle` / assistant messages, restore the true
                        // physical status (`Closed`) when the dead shim had exited cleanly and no
                        // newer driver is live.
                        if !another_driver_live && saw_offline_exit {
                            let aid_cl = agent_id.to_string();
                            if let Ok(Some(closed_ag)) = self
                                .try_store(move |s| -> anyhow::Result<Option<AgentSummary>> {
                                    s.update_agent_status(&aid_cl, &AgentStatus::Closed)?;
                                    Ok(s.get_agent(&aid_cl)?)
                                })
                                .await
                            {
                                let _ = self
                                    .broadcast_tx
                                    .send(DaemonBroadcast::AgentUpdated(closed_ag));
                            }
                        }
                    }
                    if same_active_gen && highest_boundary > confirmed_cursor {
                        if highest_boundary > exit_snap.latest_seq {
                            anyhow::bail!(
                                "refusing to commit offline shim cursor {highest_boundary} above authoritative exit watermark {}",
                                exit_snap.latest_seq
                            );
                        }
                        let aid_adv = agent_id.to_string();
                        let sgen_adv = row.shim_generation_id.clone();
                        let _ = self
                            .try_store(move |s| {
                                s.set_agent_shim_cursor_for_generation(
                                    &aid_adv,
                                    &sgen_adv,
                                    highest_boundary,
                                )
                            })
                            .await;
                    }
                    // Clean up all consumed attribution journals and exit-ledger files (0 leftover!).
                    for j in &journals {
                        let _ = tokio::fs::remove_file(&j.path).await;
                    }
                    for lp in &ledger_paths {
                        orbit_shim::remove_exit_ledger(lp);
                    }
                    Ok(DeadShimRecoveryOutcome::RecoveredOfflineAndCommitted {
                        dispatched_after_seq: Some(dseq),
                    })
                }
                _ => Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                    "original shim `{effective_inst_id}` exit ledger did not prove delivery with a reliable frame boundary; preserved {preserved_frame_count} frame(s) on disk"
                ))),
            }
        })
    }
}
