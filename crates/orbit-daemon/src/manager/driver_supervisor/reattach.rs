//! Reconnect to a surviving shim, verify replay evidence, and hydrate the driver.

use super::*;

pub(super) struct PreBootReattachAudit {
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

pub(super) struct ReattachProbeOutcome {
    pub(super) shim_reattach_state: orbit_shim::ShimReattachState,
    pub(super) extra_queried_dispatched: Vec<orbit_shim::DispatchedPromptRecord>,
    pub(super) reattach_write_statuses: HashMap<String, orbit_shim::ShimWriteStatus>,
    pub(super) pre_audit: Option<PreBootReattachAudit>,
}

pub(super) struct HydratedDriverReattach {
    pub(super) persisted_reattach_state: orbit_providers::driver::ReattachPersistenceContext,
    pub(super) persisted_open_assistant_segments: Vec<(String, String)>,
    pub(super) persisted_turn_step_seq: u64,
    pub(super) replay_shim_after_seq: Option<u64>,
    pub(super) has_reattach_frame_gap: bool,
    pub(super) fallback_fresh_shim_generation_id: Option<String>,
}

impl AgentOrchestrator {
    pub(super) async fn probe_or_reattach_shim(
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
    pub(super) async fn hydrate_driver_reattach_state(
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
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::TimelineLive(ev.into()));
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
                        let _ = self
                            .broadcast_tx
                            .send(DaemonBroadcast::TimelineLive(ev.into()));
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
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::TimelineLive(ev.into()));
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
        let (
            persisted_rpc_bindings,
            persisted_pending_control_ops,
            persisted_rpc_id_watermark,
            persisted_native_turn_id,
        ): (
            Vec<orbit_providers::driver::PersistedRpcBinding>,
            Vec<orbit_providers::driver::PersistedControlOpItem>,
            Option<i64>,
            Option<String>,
        ) = if reattach_existing_shim {
            let aid_rpc_boot = summary.agent_id.clone();
            let sgen_rpc_boot = shim_generation_id.to_string();
            let active_tid_boot = persisted_active_turn_id.map(ToOwned::to_owned);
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
                let native_tid = active_tid_boot.as_deref().and_then(|tid| {
                    s.get_turn_provider_turn_id(&aid_rpc_boot, tid)
                        .ok()
                        .flatten()
                });
                (bindings, pending_ops, wm, native_tid)
            })
            .await
            .unwrap_or_default()
        } else {
            (Vec::new(), Vec::new(), None, None)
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
            persisted_native_turn_id,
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
}
