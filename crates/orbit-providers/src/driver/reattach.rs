//! Surviving shim reattachment, replay bounds, segment guards, and deferred prompt rehydration.

use std::collections::{HashMap, VecDeque};

use super::receipts::PromptMessageIdDeduper;
use super::types::{
    AlreadyDispatchedTurn, DeferredPromptPriority, OpenSegmentReattachProvenance,
    PersistedDeferredPrompt, QueuedDriverPrompt, ReattachTurnSwitch, SessionLaunchConfig,
};

/// Computes effective earliest replayable frame sequence across surviving shim ring + persisted
/// attribution journals (R27-01).
pub fn effective_reattach_earliest_seq(
    shim_earliest_buffered_seq: u64,
    persisted_earliest_seq: Option<u64>,
) -> u64 {
    match (shim_earliest_buffered_seq, persisted_earliest_seq) {
        (0, Some(p)) => p,
        (s, Some(p)) if p > 0 => s.min(p),
        (s, _) => s,
    }
}

/// Holds persisted open (`streaming == true`) assistant segments whose `covered_through_shim_seq`
/// is strictly greater than the cold-reattach `boot_seq` (`confirmed_cursor`) (R22-02).
///
/// Keeping post-cursor open segments deferred until replay actually reaches their segment prevents
/// an earlier missing tool/thought frame (e.g. frame 4 tool_call before frame 5 `_2`) from
/// prematurely closing `_2` and allocating a duplicate `_3`.
#[derive(Debug, Default, Clone)]
pub struct DeferredOpenSegments {
    by_item_id: HashMap<String, String>,
}

impl DeferredOpenSegments {
    pub fn insert(&mut self, item_id: String, text: String) {
        if !item_id.is_empty() {
            self.by_item_id.insert(item_id, text);
        }
    }

    pub fn take(&mut self, item_id: &str) -> Option<String> {
        self.by_item_id.remove(item_id)
    }

    pub fn clear(&mut self) {
        self.by_item_id.clear();
    }
}

/// Shared pure calculation of a cold-reattaching provider's initial consumed cursor (`boot_seq`)
/// and replay fence target (`replay_target_seq`) across all 6 providers (R20-01):
/// - NEVER treats `AttachAck.latest_seq` as an already-consumed cursor unless the caller
///   explicitly passed `shim_after_seq == Some(u64::MAX)` (skip-replay tail attach);
/// - Whenever `ack_latest_seq > boot_seq`, arms `replay_target_seq = ack_latest_seq` so inbound
///   `DriverCommand`s wait until buffered frames through `ack_latest_seq` actually arrive and
///   `emit_shim_frame_boundary(boot_seq)` NEVER advances SQLite's cursor past undelivered frames.
pub fn resolve_reattach_replay_bounds(
    is_reattached: bool,
    cfg_shim_after_seq: Option<u64>,
    tracker_seq: u64,
    ack_latest_seq: u64,
) -> (u64, u64) {
    if !is_reattached {
        return (tracker_seq, 0);
    }
    let boot_seq = match cfg_shim_after_seq {
        Some(u64::MAX) => ack_latest_seq,
        Some(seq) => seq,
        None => tracker_seq,
    };
    let replay_target_seq = if ack_latest_seq > boot_seq {
        ack_latest_seq
    } else {
        0
    };
    (boot_seq, replay_target_seq)
}

/// Shared pure frame-evidence deduplication guard for cold-reattached open assistant segments
/// across streaming providers (R18-04 / R19-03):
/// - Skips ONLY replayed frames with `frame_seq <= covered_through_shim_seq` whose text is
///   provably already folded into preloaded SQLite / new-format spill state;
/// - NEVER applies string-overlap, prefix/suffix, or substring-containment heuristics, so
///   legitimate repeated model deltas (e.g. repeated `"AAA-prefix"` or `"green"` on frame 4) are
///   always preserved verbatim.
#[derive(Debug, Default)]
pub struct ReattachSegmentGuard {
    provenance: HashMap<String, OpenSegmentReattachProvenance>,
}

impl ReattachSegmentGuard {
    pub fn new(provenance: &HashMap<String, OpenSegmentReattachProvenance>) -> Self {
        Self {
            provenance: provenance.clone(),
        }
    }

    pub fn clear(&mut self) {
        self.provenance.clear();
    }

    pub fn insert_provenance(&mut self, item_id: String, prov: OpenSegmentReattachProvenance) {
        self.provenance.insert(item_id, prov);
    }

    pub fn is_ambiguous_legacy(&self, item_id: &str) -> bool {
        self.provenance
            .get(item_id)
            .is_some_and(|p| p.ambiguous_ring_evicted_legacy)
    }

    /// Maps `item_id` to an isolated `{item_id}__reconcile_replay` segment when the original
    /// legacy open segment has unverifiable ring-evicted provenance (R21-05), returning
    /// `(effective_item_id, is_reconcile_isolated)`.
    pub fn resolve_replay_item_id(&self, item_id: &str) -> (String, bool) {
        if self.is_ambiguous_legacy(item_id) {
            (format!("{item_id}__reconcile_replay"), true)
        } else {
            (item_id.to_string(), false)
        }
    }

    /// Applies an incoming streaming delta `chunk` for `item_id` from `frame_seq` onto `accum`.
    /// Returns `true` when `accum` changed and should be emitted, or `false` when `frame_seq` is
    /// provably `<= covered_through_shim_seq` (already folded into preloaded state).
    pub fn apply_chunk(
        &mut self,
        item_id: &str,
        accum: &mut String,
        chunk: &str,
        frame_seq: Option<u64>,
    ) -> bool {
        if let Some(seq) = frame_seq
            && let Some(prov) = self.provenance.get(item_id)
            && prov.covered_through_shim_seq > 0
            && seq <= prov.covered_through_shim_seq
        {
            return false;
        }
        accum.push_str(chunk);
        true
    }
}

/// Attempts to reattach to a surviving stdio shim without EVER killing or replacing a process that
/// is still alive (`AliveButBusy`) (R18-01).
/// - `Ok(Some(client))` => attached to surviving shim (`is_reattached = true`);
/// - `Ok(None)` => shim is `ConfirmedDead` (or `!cfg.reattach_existing_shim`), safe to spawn fresh;
/// - `Err(msg)` => surviving shim is STILL ALIVE (`AliveButBusy`); callers MUST fail without
///   killing the shim or resetting `shim_cursor_generation`.
pub async fn try_reattach_surviving_shim(
    cfg: &SessionLaunchConfig,
) -> Result<Option<orbit_shim::ShimClient>, String> {
    if let Some(ref slot) = cfg.persisted_reattach_state.offline_replay_shim
        && let Some(client) = slot.take()
    {
        return Ok(Some(client));
    }
    if !cfg.reattach_existing_shim {
        return Ok(None);
    }
    for attempt in 0..2 {
        match orbit_shim::reattach_existing_shim_after(&cfg.shim_socket, cfg.shim_after_seq).await {
            orbit_shim::ShimReattachOutcome::Attached(client) => return Ok(Some(client)),
            orbit_shim::ShimReattachOutcome::ConfirmedDead => return Ok(None),
            orbit_shim::ShimReattachOutcome::AliveButBusy(reason) => {
                if attempt == 0 {
                    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                    continue;
                }
                return Err(format!(
                    "surviving shim is still alive but transiently busy ({reason}); preserving process and cursor generation"
                ));
            }
        }
    }
    Err("surviving shim is still alive but transiently busy".into())
}

/// Authoritative frame-boundary reattach replay router shared across all 6 provider drivers
/// (R16-01 / R17-01 / R18-03 / R19-01 / R19-04):
/// - NEVER silently drops unconfirmed shim frames `> confirmed_shim_cursor` (even if a turn or a
///   later turn was already settled in SQLite); instead routes settled historical turns with
///   `historical_recovery = true` so SQLite's frame-and-identity idempotency recovers any earlier
///   failed sibling write (`AAA-proof-of-work-finished`, `missing-sibling`) without duplicating or
///   reordering already-persisted events;
/// - Merges both `AttachAck::dispatched_prompts` and per-key `QueryDispatched` hits
///   (`extra_dispatched`) so deferred prompts aged out of the 4,096 snapshot still resume their
///   original in-flight execution without re-queueing or wedging follow-ups (R19-04);
/// - Retains the exact `dispatched_after_seq` boundary per turn and discards gap-evicted dead
///   turns whose entire output window predates `earliest_buffered_seq`.
#[derive(Debug, Default)]
pub struct ReattachReplayRouter {
    pending_turns: VecDeque<AlreadyDispatchedTurn>,
    reattach_latest_seq: u64,
    replay_target_seq: u64,
}

impl ReattachReplayRouter {
    pub fn has_pending_turns(&self) -> bool {
        !self.pending_turns.is_empty()
    }

    pub fn reattach_latest_seq(&self) -> u64 {
        self.reattach_latest_seq
    }

    /// Returns `true` while buffered shim frames up to `replay_target_seq` are still draining
    /// right after cold reattach so new inbound `DriverCommand`s wait ~ms for replay completion
    /// instead of interleaving into the middle of replayed historical turns (R19-01).
    pub fn is_replaying(&self, last_seen_frame_seq: u64) -> bool {
        self.replay_target_seq > 0 && last_seen_frame_seq < self.replay_target_seq
    }

    /// Pops an already-dispatched **unsettled** follow-up turn at idle reattach boot ONLY when its
    /// `dispatched_after_seq <= boot_seq` AND `eligible_for_boot_activation == true`, proving both
    /// that earlier turn frames were consumed before cold reattach AND that positive provenance
    /// justifies activating it as a live foreground turn (R17-01 / R19-01). Historical recovery
    /// turns activate strictly on demand in [`take_turn_for_frame`] when their frames actually
    /// arrive from the shim.
    pub fn pop_ready_at_boot(&mut self, boot_seq: u64) -> Option<QueuedDriverPrompt> {
        if self.pending_turns.front().is_some_and(|t| {
            !t.historical_recovery
                && t.eligible_for_boot_activation
                && t.dispatched_after_seq <= boot_seq
        }) {
            self.pending_turns.pop_front().map(|t| t.prompt)
        } else {
            None
        }
    }

    /// Checks whether incoming replayed frame `frame_seq` has crossed into a dispatched turn
    /// (unsettled live follow-up OR settled historical turn replaying unconfirmed frames
    /// `> confirmed_shim_cursor` for idempotent missing-event recovery), discarding any earlier
    /// gap-evicted entries and returning the exact owning turn when it differs from
    /// `current_active_turn` (R17-01 / R19-01).
    pub fn take_turn_for_frame(
        &mut self,
        frame_seq: Option<u64>,
        current_active_turn: Option<&str>,
    ) -> Option<ReattachTurnSwitch> {
        let seq = frame_seq?;
        if self.reattach_latest_seq == 0 || seq > self.reattach_latest_seq {
            return None;
        }
        let mut matched: Option<AlreadyDispatchedTurn> = None;
        while let Some(front) = self.pending_turns.front() {
            if front.dispatched_after_seq < seq {
                matched = self.pending_turns.pop_front();
            } else {
                break;
            }
        }
        let chosen = matched?;
        if current_active_turn == Some(chosen.prompt.turn_id.as_str()) {
            return None;
        }
        Some(ReattachTurnSwitch {
            prompt: chosen.prompt,
            historical_recovery: chosen.historical_recovery,
        })
    }

    /// Pops the next already-dispatched **unsettled** follow-up turn right after an active turn
    /// completes at `frame_seq`, ONLY when `frame_seq >= next.dispatched_after_seq` (or
    /// `frame_seq` is `None`) so an earlier turn's completion NEVER prematurely activates a later
    /// turn (R17-01 / R19-01).
    pub fn pop_ready_on_turn_end(&mut self, frame_seq: Option<u64>) -> Option<QueuedDriverPrompt> {
        let ready = self.pending_turns.front().is_some_and(|t| {
            !t.historical_recovery && frame_seq.is_none_or(|s| s >= t.dispatched_after_seq)
        });
        if ready {
            self.pending_turns.pop_front().map(|t| t.prompt)
        } else {
            None
        }
    }
}

/// Hydrates persisted driver-deferred prompts into a provider's internal priority queues on cold
/// reattach, reconciling against BOTH the surviving shim's `AttachAck` (`shim_dispatched`) AND
/// per-key `QueryDispatched` hits (`extra_dispatched`) plus SQLite `settled_turn_ids` and
/// `settled_within_confirmed_cursor` (R15-01 / R16-01 / R17-01 / R19-01 / R19-04):
/// - Unsettled prompts NOT yet written by the surviving shim enter the priority queues so they
///   dispatch exact-once after the active turn settles;
/// - Unsettled prompts ALREADY written to `child_stdin` by the surviving shim (whether present in
///   the 4,096 snapshot or found via `QueryDispatched`) enter `ReattachReplayRouter::pending_turns`
///   (`historical_recovery = false`) WITH their exact `dispatched_after_seq` boundary;
/// - Settled turns NOT proven finished `<= boot_seq` (`!settled_within_confirmed_cursor`) and not
///   evicted by a ring gap enter `ReattachReplayRouter::pending_turns` with
///   `historical_recovery = true` so frames `> confirmed_shim_cursor` still in the ring replay
///   under their original `turn_id` and recover any missing replies/tools idempotently (R19-01).
#[allow(clippy::too_many_arguments)]
pub fn hydrate_persisted_deferred_prompts(
    persisted: &[PersistedDeferredPrompt],
    shim_dispatched: &[orbit_shim::DispatchedPromptRecord],
    extra_dispatched: &[orbit_shim::DispatchedPromptRecord],
    settled_turn_ids: &std::collections::HashSet<String>,
    settled_within_confirmed_cursor: &std::collections::HashSet<String>,
    current_active_turn_id: Option<&str>,
    boot_seq: u64,
    earliest_buffered_seq: u64,
    reattach_latest_seq: u64,
    seen_prompt_ids: &mut PromptMessageIdDeduper,
    pending_interrupt_replacement: &mut Option<QueuedDriverPrompt>,
    pending_human_steers: &mut VecDeque<QueuedDriverPrompt>,
    pending_prompts: &mut VecDeque<QueuedDriverPrompt>,
) -> ReattachReplayRouter {
    let empty_pending_dispatches = std::collections::HashSet::new();
    hydrate_persisted_deferred_prompts_with_settlement(
        persisted,
        shim_dispatched,
        extra_dispatched,
        settled_turn_ids,
        settled_within_confirmed_cursor,
        current_active_turn_id,
        boot_seq,
        earliest_buffered_seq,
        reattach_latest_seq,
        false,
        0,
        &empty_pending_dispatches,
        seen_prompt_ids,
        pending_interrupt_replacement,
        pending_human_steers,
        pending_prompts,
    )
}

/// Settlement-aware cold-reattach hydration used by all 6 provider drivers.
///
/// Strictly decouples historical frame attribution from live foreground turn activation:
/// - Explicit `persisted` (`driver_deferred_prompts`) rows that are unsettled remain eligible for
///   boot activation (`eligible_for_boot_activation = true`) when already written to stdin.
/// - Shim-only `DispatchedPromptRecord`s (not in `driver_deferred_prompts`) that causally predate
///   `max_settled_shim_seq` OR occur on a foreground-settled agent (`persisted_status_settled_at_boot`)
///   without an active `pending_prompt_dispatches` entry NEVER boot-activate as live `Running` and
///   are pruned completely when `reattach_latest_seq <= boot_seq` (so they cannot block
///   `pending_turns.front()` or resurrect dead turns). When `reattach_latest_seq > boot_seq`,
///   pre-settlement turns enter strictly as `historical_recovery = true` for idempotent frame replay.
#[allow(clippy::too_many_arguments)]
pub fn hydrate_persisted_deferred_prompts_with_settlement(
    persisted: &[PersistedDeferredPrompt],
    shim_dispatched: &[orbit_shim::DispatchedPromptRecord],
    extra_dispatched: &[orbit_shim::DispatchedPromptRecord],
    settled_turn_ids: &std::collections::HashSet<String>,
    settled_within_confirmed_cursor: &std::collections::HashSet<String>,
    current_active_turn_id: Option<&str>,
    boot_seq: u64,
    earliest_buffered_seq: u64,
    reattach_latest_seq: u64,
    persisted_status_settled_at_boot: bool,
    max_settled_shim_seq: u64,
    active_pending_dispatch_turn_ids: &std::collections::HashSet<String>,
    seen_prompt_ids: &mut PromptMessageIdDeduper,
    pending_interrupt_replacement: &mut Option<QueuedDriverPrompt>,
    pending_human_steers: &mut VecDeque<QueuedDriverPrompt>,
    pending_prompts: &mut VecDeque<QueuedDriverPrompt>,
) -> ReattachReplayRouter {
    // R19-04: Merge `AttachAck` snapshot + exact per-key `QueryDispatched` hits (deduped by
    // `message_id`), preserving `dispatched_after_seq` chronological order.
    let mut merged_seen: std::collections::HashSet<String> = std::collections::HashSet::new();
    let mut effective_dispatched: Vec<orbit_shim::DispatchedPromptRecord> = Vec::new();
    for rec in extra_dispatched.iter().chain(shim_dispatched.iter()) {
        if merged_seen.insert(rec.message_id.clone()) {
            effective_dispatched.push(rec.clone());
        }
    }
    effective_dispatched.sort_by_key(|r| r.dispatched_after_seq);

    let mut boundaries: Vec<(u64, usize, String, bool)> = effective_dispatched
        .iter()
        .enumerate()
        .filter_map(|(idx, rec)| {
            let tid = rec
                .turn_id
                .as_deref()
                .map(str::trim)
                .filter(|t| !t.is_empty())?;
            let settled = settled_turn_ids.contains(tid);
            Some((rec.dispatched_after_seq, idx, tid.to_string(), settled))
        })
        .collect();
    boundaries.sort_by_key(|(seq, idx, _, _)| (*seq, *idx));

    let ring_has_gap =
        earliest_buffered_seq > 1 && boot_seq < earliest_buffered_seq.saturating_sub(1);

    let is_evicted_by_ring_gap = |after_seq: u64, tid: &str| -> bool {
        if !ring_has_gap {
            return false;
        }
        boundaries.iter().any(|(b_seq, _, b_tid, _)| {
            b_tid != tid && *b_seq >= after_seq && *b_seq < earliest_buffered_seq
        })
    };

    let superseded_before_or_at_boot = |after_seq: u64, tid: &str| -> bool {
        boundaries
            .iter()
            .any(|(b_seq, _, b_tid, _)| b_tid != tid && *b_seq > after_seq && *b_seq <= boot_seq)
    };

    let mut already_dispatched: Vec<(u64, usize, AlreadyDispatchedTurn)> = Vec::new();
    let mut accounted_mids: std::collections::HashSet<String> = std::collections::HashSet::new();

    for (idx, item) in persisted.iter().enumerate() {
        let _ = seen_prompt_ids.is_duplicate_and_record(Some(&item.message_id));
        if settled_turn_ids.contains(&item.turn_id) {
            continue;
        }
        if let Some(rec) = effective_dispatched
            .iter()
            .find(|r| r.message_id == item.message_id)
        {
            accounted_mids.insert(item.message_id.clone());
            let needs_routing = current_active_turn_id != Some(item.turn_id.as_str())
                || rec.dispatched_after_seq > boot_seq;
            if needs_routing && !is_evicted_by_ring_gap(rec.dispatched_after_seq, &item.turn_id) {
                already_dispatched.push((
                    rec.dispatched_after_seq,
                    idx,
                    AlreadyDispatchedTurn {
                        prompt: QueuedDriverPrompt {
                            turn_id: item.turn_id.clone(),
                            prompt: item.prompt.clone(),
                            message_ids: item.message_ids.clone(),
                            message_id: Some(item.message_id.clone()),
                        },
                        dispatched_after_seq: rec.dispatched_after_seq,
                        historical_recovery: false,
                        eligible_for_boot_activation: true,
                    },
                ));
            }
            continue;
        }
        let queued = QueuedDriverPrompt {
            turn_id: item.turn_id.clone(),
            prompt: item.prompt.clone(),
            message_ids: item.message_ids.clone(),
            message_id: Some(item.message_id.clone()),
        };
        match item.priority {
            DeferredPromptPriority::InterruptReplacement => {
                *pending_interrupt_replacement = Some(queued);
            }
            DeferredPromptPriority::HumanSteer => {
                pending_human_steers.push_back(queued);
            }
            DeferredPromptPriority::Queue => {
                pending_prompts.push_back(queued);
            }
        }
    }

    for (offset, rec) in effective_dispatched.iter().enumerate() {
        let _ = seen_prompt_ids.is_duplicate_and_record(Some(&rec.message_id));
        if accounted_mids.contains(&rec.message_id) {
            continue;
        }
        let Some(ref tid) = rec.turn_id else {
            continue;
        };
        if tid.is_empty() || is_evicted_by_ring_gap(rec.dispatched_after_seq, tid) {
            continue;
        }
        if settled_turn_ids.contains(tid) {
            // R19-01: Any settled turn NOT proven completely finished at or before
            // `confirmed_shim_cursor` (`boot_seq`) whose frames may still replay from the ring
            // enters `pending_turns` with `historical_recovery = true` so missing replies/tools
            // are recovered under their exact original `turn_id`!
            let finished_within_boot = settled_within_confirmed_cursor.contains(tid)
                || superseded_before_or_at_boot(rec.dispatched_after_seq, tid);
            if !finished_within_boot
                && reattach_latest_seq > boot_seq
                && current_active_turn_id != Some(tid.as_str())
            {
                already_dispatched.push((
                    rec.dispatched_after_seq,
                    persisted.len() + offset,
                    AlreadyDispatchedTurn {
                        prompt: QueuedDriverPrompt {
                            turn_id: tid.clone(),
                            prompt: String::new(),
                            message_ids: Vec::new(),
                            message_id: Some(rec.message_id.clone()),
                        },
                        dispatched_after_seq: rec.dispatched_after_seq,
                        historical_recovery: true,
                        eligible_for_boot_activation: false,
                    },
                ));
            }
            continue;
        }
        let predates_settlement =
            max_settled_shim_seq > 0 && rec.dispatched_after_seq < max_settled_shim_seq;
        let has_live_dispatch_proof = active_pending_dispatch_turn_ids.contains(tid);
        if predates_settlement && !has_live_dispatch_proof {
            // Causally proven to predate a persisted foreground settlement (`Idle`/`Closed`/
            // `Error`/`waiting:*`) with no active pending dispatch: never resurrect as live
            // `Running` at boot. Keep strictly as `historical_recovery` ONLY if unconfirmed
            // frames remain in the shim ring; otherwise prune completely so it cannot block
            // `pending_turns.front()`.
            if reattach_latest_seq > boot_seq
                && current_active_turn_id != Some(tid.as_str())
                && !superseded_before_or_at_boot(rec.dispatched_after_seq, tid)
            {
                already_dispatched.push((
                    rec.dispatched_after_seq,
                    persisted.len() + offset,
                    AlreadyDispatchedTurn {
                        prompt: QueuedDriverPrompt {
                            turn_id: tid.clone(),
                            prompt: String::new(),
                            message_ids: Vec::new(),
                            message_id: Some(rec.message_id.clone()),
                        },
                        dispatched_after_seq: rec.dispatched_after_seq,
                        historical_recovery: true,
                        eligible_for_boot_activation: false,
                    },
                ));
            }
            continue;
        }
        if persisted_status_settled_at_boot
            && rec.dispatched_after_seq <= boot_seq
            && !has_live_dispatch_proof
        {
            // Agent is already foreground-settled at boot (`Idle`/`Closed`/`Error`/`waiting:*`)
            // and this shim-only record has no active `pending_prompt_dispatches` or
            // `driver_deferred_prompts` provenance. Only route frames strictly as
            // `historical_recovery = true` if unconfirmed frames remain (`reattach_latest_seq >
            // boot_seq`) so benign notifications never synthesize a phantom `Running` turn;
            // otherwise prune completely.
            if reattach_latest_seq > boot_seq
                && current_active_turn_id != Some(tid.as_str())
                && !superseded_before_or_at_boot(rec.dispatched_after_seq, tid)
            {
                already_dispatched.push((
                    rec.dispatched_after_seq,
                    persisted.len() + offset,
                    AlreadyDispatchedTurn {
                        prompt: QueuedDriverPrompt {
                            turn_id: tid.clone(),
                            prompt: String::new(),
                            message_ids: Vec::new(),
                            message_id: Some(rec.message_id.clone()),
                        },
                        dispatched_after_seq: rec.dispatched_after_seq,
                        historical_recovery: true,
                        eligible_for_boot_activation: false,
                    },
                ));
            }
            continue;
        }
        if rec.dispatched_after_seq > boot_seq
            || (current_active_turn_id != Some(tid.as_str())
                && !superseded_before_or_at_boot(rec.dispatched_after_seq, tid))
        {
            let boot_eligible = !predates_settlement
                && (!persisted_status_settled_at_boot || has_live_dispatch_proof);
            already_dispatched.push((
                rec.dispatched_after_seq,
                persisted.len() + offset,
                AlreadyDispatchedTurn {
                    prompt: QueuedDriverPrompt {
                        turn_id: tid.clone(),
                        prompt: String::new(),
                        message_ids: Vec::new(),
                        message_id: Some(rec.message_id.clone()),
                    },
                    dispatched_after_seq: rec.dispatched_after_seq,
                    historical_recovery: false,
                    eligible_for_boot_activation: boot_eligible,
                },
            ));
        }
    }

    already_dispatched.sort_by_key(|(seq, idx, _)| (*seq, *idx));
    let replay_target_seq = if reattach_latest_seq > boot_seq {
        reattach_latest_seq
    } else {
        0
    };
    ReattachReplayRouter {
        pending_turns: already_dispatched.into_iter().map(|(_, _, q)| q).collect(),
        reattach_latest_seq,
        replay_target_seq,
    }
}
