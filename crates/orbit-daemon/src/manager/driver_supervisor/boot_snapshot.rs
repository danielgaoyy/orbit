//! SQLite snapshot and prompt reconciliation before driver startup.

use super::*;

pub(super) struct DriverBootStoreSnapshot {
    pub(super) extra_dir_strs: Vec<String>,
    pub(super) profile: Option<orbit_protocol::AgentProfile>,
    pub(super) persisted_running_bg_tasks: Vec<PersistedBackgroundTask>,
    pub(super) shim_after_seq: Option<u64>,
    pub(super) shim_generation_id: String,
    pub(super) persisted_shim_instance_id: String,
    pub(super) persisted_active_turn_id: Option<String>,
    pub(super) persisted_prior_settled_turn_id: Option<String>,
    pub(super) delivered_pending_dispatches: Vec<(
        orbit_store::StoredPendingPromptDispatch,
        Vec<orbit_store::StoredTurnReplayTailRecord>,
    )>,
    pub(super) persisted_turn_step_seq: u64,
    pub(super) persisted_turn_step_seqs: HashMap<String, u64>,
    pub(super) persisted_historical_open_segments:
        HashMap<String, Vec<orbit_providers::driver::PersistedOpenSegment>>,
    pub(super) persisted_pending_permissions:
        Vec<orbit_providers::driver::PersistedPendingPermission>,
    pub(super) persisted_open_assistant_segments: Vec<orbit_store::StoredOpenStreamingSegment>,
    pub(super) main_finalized_item_ids: std::collections::HashSet<String>,
    pub(super) persisted_deferred_prompts: Vec<PersistedDeferredPrompt>,
    pub(super) persisted_in_flight_prompts: Vec<orbit_providers::driver::UncertainPromptDispatch>,
    pub(super) persisted_settled_turn_ids: std::collections::HashSet<String>,
    pub(super) settled_within_confirmed_cursor: std::collections::HashSet<String>,
    pub(super) acked_reconciled_message_ids: Vec<String>,
    pub(super) active_replay_checkpoints: Vec<orbit_store::StoredTurnReplayCheckpoint>,
    pub(super) extra_checkpoint_tails:
        HashMap<String, Vec<orbit_store::StoredTurnReplayTailRecord>>,
    pub(super) store_fallback_handoff: Option<String>,
    pub(super) effective_boot_status: AgentStatus,
    pub(super) max_settled_shim_seq: u64,
    pub(super) active_pending_dispatch_turn_ids: std::collections::HashSet<String>,
    pub(super) healed_phantom_broadcast: Option<(TimelineEvent, AgentSummary)>,
}

impl AgentOrchestrator {
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn load_driver_boot_store_snapshot(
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
                    let mut excluded_reattach_tids = future_dispatched_tids;
                    // When an agent is `Idle` on cold reattach and the surviving shim has full
                    // non-truncated prompt tracking with zero unread frames, any recent
                    // `UserPrompt` that was never dispatched to this shim (and has no pending
                    // dispatch / in-flight write) cannot be an active turn on the shim — excluding
                    // it prevents already-contaminated idle sessions from re-deadlocking.
                    if matches!(status_boot, AgentStatus::Idle)
                        && shim_reattach_boot.prompt_tracking
                        && !shim_reattach_boot.tracking_truncated
                        && shim_reattach_boot
                            .latest_seq
                            .is_some_and(|latest| latest <= confirmed_cur)
                    {
                        let shim_known_tids: std::collections::HashSet<String> = extra_queried_boot
                            .iter()
                            .chain(shim_reattach_boot.dispatched_prompts.iter())
                            .filter_map(|r| r.turn_id.as_deref())
                            .map(str::trim)
                            .filter(|t| !t.is_empty())
                            .map(ToOwned::to_owned)
                            .chain(
                                delivered_with_tails
                                    .iter()
                                    .map(|(d, _)| d.turn_id.clone()),
                            )
                            .chain(in_flight_prompts.iter().map(|u| u.turn_id.clone()))
                            .collect();
                        if let Ok(recent) = s.fetch_recent_timeline(&aid_boot, 40) {
                            let mut saw_settled = false;
                            for ev in recent.iter().rev() {
                                match &ev.payload {
                                    TimelinePayload::StatusChanged {
                                        status:
                                            AgentStatus::Idle
                                            | AgentStatus::Closed
                                            | AgentStatus::Error { .. }
                                            | AgentStatus::Waiting { .. },
                                    } => {
                                        saw_settled = true;
                                    }
                                    TimelinePayload::UserPrompt { .. } if !saw_settled => {
                                        if let Some(ref tid) = ev.turn_id
                                            && !tid.is_empty()
                                            && !shim_known_tids.contains(tid)
                                        {
                                            excluded_reattach_tids.insert(tid.clone());
                                        }
                                    }
                                    _ => {}
                                }
                            }
                        }
                    }
                    let raw_active_tid = s.infer_reattach_active_turn_id_excluding(
                        &aid_boot,
                        &status_boot,
                        &excluded_reattach_tids,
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
                        s.latest_committed_turn_id_excluding(&aid_boot, &excluded_reattach_tids)
                    } else {
                        None
                    };
                    let step_seq = active_tid
                        .as_deref()
                        .and_then(|tid| turn_step_seqs.get(tid).copied())
                        .unwrap_or(0);
                    // When cold-reattaching a foreground-settled (`Idle`/`Waiting`/`Error`/`Closed`)
                    // session with no active turn and zero unread shim frames, self-heal any
                    // orphaned `streaming == true` rows left by unsolicited idle provider updates
                    // rather than feeding them back into the reattached driver as active segments.
                    let open_segs = if active_tid.is_none() && !status_boot.is_foreground_busy() {
                        if shim_reattach_boot
                            .latest_seq
                            .is_some_and(|latest| latest <= confirmed_cur)
                        {
                            let _ = s.finalize_all_open_streaming_assistant_messages(&aid_boot);
                        }
                        Vec::new()
                    } else {
                        s.list_open_streaming_assistant_segments_with_source(
                            &aid_boot,
                            active_tid.as_deref(),
                        )
                    };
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
}
