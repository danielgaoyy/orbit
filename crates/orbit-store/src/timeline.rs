//! Daemon timeline append, coalescing, pagination, rewind, clone, checkpoints, and tool-call settlement.

use std::collections::{HashMap, HashSet};

use chrono::{DateTime, Utc};
use orbit_protocol::{
    AgentStatus, AgentSummary, BackgroundTaskInfo, PromptBadge, TimelineEvent,
    TimelineOutlinePrompt, TimelinePayload, ToolCallDetail, ToolCallStatus,
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};

use crate::{
    AGENT_SELECT_COLS, OrbitStore, StoreError, map_agent_row, parse_ts, search,
    sync_provider_bg_task_for_tool_call_in_tx, sync_turn_lifecycle_for_status_in_tx,
};

/// Atomic result of [`OrbitStore::clone_timeline_events_up_to`], computed inside the same
/// `IMMEDIATE` transaction as the copy so callers avoid TOCTOU races.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClonedTimelineOutcome {
    pub new_latest_seq: u64,
    pub copied_count: usize,
    pub cloned_full_tail: bool,
    pub effective_source_seq: Option<u64>,
}

#[derive(Debug, Clone)]
pub struct RewoundTimeline {
    pub agent: AgentSummary,
    pub events: Vec<TimelineEvent>,
    pub restored_prompt: Option<String>,
}

impl OrbitStore {
    pub fn latest_user_prompt_seq(&self, agent_id: &str) -> Result<u64, StoreError> {
        let conn = self.read_conn()?;
        Ok(conn.query_row("SELECT COALESCE(MAX(seq),0) FROM timeline_events WHERE agent_id=? AND event_type='user_prompt'",[agent_id],|r|r.get(0))?)
    }
    /// Fetch the most recent `limit` timeline events for an agent in chronological (`seq ASC`) order.
    pub fn fetch_recent_timeline(
        &self,
        agent_id: &str,
        limit: usize,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM timeline_events
             WHERE agent_id = ?1
             ORDER BY seq DESC
             LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![agent_id, limit as i64], |row| {
            let seq = row.get::<_, i64>(0)? as u64;
            let epoch = row.get::<_, u32>(1)?;
            let ag_id: String = row.get(2)?;
            let turn_id: Option<String> = row.get(3)?;
            let ts_str: String = row.get(4)?;
            let payload_str: String = row.get(5)?;
            Ok((seq, epoch, ag_id, turn_id, ts_str, payload_str))
        })?;
        let mut events = Vec::new();
        for row in rows {
            let (seq, epoch, ag_id, turn_id, ts_str, payload_str) = row?;
            let payload: TimelinePayload = serde_json::from_str(&payload_str)?;
            events.push(TimelineEvent {
                seq,
                epoch,
                agent_id: ag_id,
                turn_id,
                timestamp: parse_ts(&ts_str),
                payload,
            });
        }
        events.reverse();
        Ok(events)
    }
    /// Atomically append a timeline event, supersede prior partial streaming chunks with the same
    /// `item_id` / `call_id`, assign a monotonic `seq`, and update the agent's `latest_seq`.
    pub fn append_timeline_event(
        &self,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        payload: TimelinePayload,
    ) -> Result<TimelineEvent, StoreError> {
        self.append_timeline_event_deduped(agent_id, epoch, turn_id, payload)
            .map(|(ev, _)| ev)
    }
    /// Same as [`Self::append_timeline_event`], additionally returning `mutated == false` when an
    /// identical `AssistantThinking` heartbeat matches the latest persisted row so callers can
    /// avoid redundant SQLite writes and duplicate `TimelineLive` broadcasts. Any mutated payload
    /// still executes `DELETE + INSERT` to strictly preserve monotonic `seq > since_seq`.
    pub fn append_timeline_event_deduped(
        &self,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        payload: TimelinePayload,
    ) -> Result<(TimelineEvent, bool), StoreError> {
        self.append_timeline_event_deduped_with_shim_source(
            agent_id, epoch, turn_id, payload, 0, "",
        )
    }
    /// Same as [`Self::append_timeline_event_deduped`], additionally persisting the originating
    /// shim frame sequence and generation `(source_shim_seq, source_shim_gen)` atomically on the
    /// `timeline_events` row (R18-03 / R18-04).
    pub fn append_timeline_event_deduped_with_shim_source(
        &self,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        payload: TimelinePayload,
        source_shim_seq: u64,
        source_shim_gen: &str,
    ) -> Result<(TimelineEvent, bool), StoreError> {
        let (ev, mutated, _) = self.append_timeline_event_deduped_with_shim_source_and_cursor(
            agent_id,
            epoch,
            turn_id,
            payload,
            source_shim_seq,
            source_shim_gen,
            None,
        )?;
        Ok((ev, mutated))
    }

    /// Appends or coalesces a timeline event AND optionally advances the generation-scoped
    /// `shim_cursor` watermark inside ONE atomic `IMMEDIATE` SQLite transaction, cutting streaming
    /// write-lock acquisitions and WAL commits in half.
    #[allow(clippy::too_many_arguments)]
    pub fn append_timeline_event_deduped_with_shim_source_and_cursor(
        &self,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        payload: TimelinePayload,
        source_shim_seq: u64,
        source_shim_gen: &str,
        advance_shim_cursor: Option<u64>,
    ) -> Result<(TimelineEvent, bool, bool), StoreError> {
        let shim_src = (source_shim_seq > 0).then_some((source_shim_seq, source_shim_gen));
        let cursor_req = advance_shim_cursor
            .filter(|&seq| seq > 0 && !source_shim_gen.is_empty())
            .map(|seq| (seq, source_shim_gen));
        let (ev_opt, mutated, cursor_advanced) = self.append_timeline_event_deduped_inner(
            agent_id, epoch, turn_id, payload, None, shim_src, cursor_req,
        )?;
        let ev = ev_opt.ok_or_else(|| {
            StoreError::InvalidArgument("uncheckpointed timeline append returned None".into())
        })?;
        Ok((ev, mutated, cursor_advanced))
    }
    /// Appends a timeline event AND advances `pending_turn_replay_checkpoints` to
    /// `(spill_index, next_byte_offset)` in ONE atomic SQLite transaction (R10-02 / R10-03).
    /// Returns `Ok(None)` without mutating `timeline_events` if `committed_spill_count >= spill_index`
    /// was already committed earlier (idempotent crash/restart replay with zero duplicates).
    #[allow(clippy::too_many_arguments)]
    pub fn append_timeline_event_deduped_with_replay_checkpoint(
        &self,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        payload: TimelinePayload,
        message_id: &str,
        checkpoint_turn_id: &str,
        spill_index: u64,
        next_byte_offset: u64,
    ) -> Result<Option<(TimelineEvent, bool)>, StoreError> {
        self.append_timeline_event_deduped_with_replay_checkpoint_and_shim_source(
            agent_id,
            epoch,
            turn_id,
            payload,
            message_id,
            checkpoint_turn_id,
            spill_index,
            next_byte_offset,
            0,
            "",
        )
    }
    /// Same as [`Self::append_timeline_event_deduped_with_replay_checkpoint`], additionally
    /// recording `(source_shim_seq, source_shim_gen)` on the committed `timeline_events` row
    /// (R18-03 / R18-04).
    #[allow(clippy::too_many_arguments)]
    pub fn append_timeline_event_deduped_with_replay_checkpoint_and_shim_source(
        &self,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        payload: TimelinePayload,
        message_id: &str,
        checkpoint_turn_id: &str,
        spill_index: u64,
        next_byte_offset: u64,
        source_shim_seq: u64,
        source_shim_gen: &str,
    ) -> Result<Option<(TimelineEvent, bool)>, StoreError> {
        let shim_src = (source_shim_seq > 0).then_some((source_shim_seq, source_shim_gen));
        let (ev_opt, mutated, _) = self.append_timeline_event_deduped_inner(
            agent_id,
            epoch,
            turn_id,
            payload,
            Some((
                message_id,
                checkpoint_turn_id,
                spill_index,
                next_byte_offset,
            )),
            shim_src,
            None,
        )?;
        Ok(ev_opt.map(|ev| (ev, mutated)))
    }
    /// Appends a batch of timeline events (e.g. `PromptDeliveryUpdated`) AND advances
    /// `pending_turn_replay_checkpoints` in ONE atomic SQLite transaction (R11-04).
    #[allow(clippy::too_many_arguments)]
    pub fn append_timeline_events_batch_with_replay_checkpoint(
        &self,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        payloads: Vec<TimelinePayload>,
        message_id: &str,
        checkpoint_turn_id: &str,
        spill_index: u64,
        next_byte_offset: u64,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if Self::replay_checkpoint_already_committed_in_tx(&tx, agent_id, message_id, spill_index)?
        {
            tx.commit()?;
            return Ok(Vec::new());
        }
        let mut out = Vec::new();
        for payload in payloads {
            let (ev, mutated) =
                self.append_timeline_event_in_tx(&tx, agent_id, epoch, turn_id, payload)?;
            if mutated {
                out.push(ev);
            }
        }
        Self::upsert_replay_checkpoint_in_tx(
            &tx,
            agent_id,
            Some((
                message_id,
                checkpoint_turn_id,
                spill_index,
                next_byte_offset,
            )),
        )?;
        tx.commit()?;
        Ok(out)
    }
    #[allow(clippy::too_many_arguments)]
    fn append_timeline_event_deduped_inner(
        &self,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        payload: TimelinePayload,
        replay_cp: Option<(&str, &str, u64, u64)>,
        shim_source: Option<(u64, &str)>,
        advance_cursor: Option<(u64, &str)>,
    ) -> Result<(Option<TimelineEvent>, bool, bool), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if let Some((cp_msg_id, _, spill_index, _)) = replay_cp
            && Self::replay_checkpoint_already_committed_in_tx(
                &tx,
                agent_id,
                cp_msg_id,
                spill_index,
            )?
        {
            tx.commit()?;
            return Ok((None, false, false));
        }
        let (ev, mutated) = self.append_timeline_event_in_tx_with_shim_source(
            &tx,
            agent_id,
            epoch,
            turn_id,
            payload,
            shim_source,
        )?;
        Self::upsert_replay_checkpoint_in_tx(&tx, agent_id, replay_cp)?;
        // Isolate optional fused `shim_cursor` advancement in a nested SQLite SAVEPOINT so any
        // `host_kv` write error or fault-injected trigger (`RAISE(ABORT)` / `RAISE(FAIL)`, R18-04)
        // rolls back only the cursor sub-step without aborting the outer `timeline_events` commit.
        let cursor_advanced = if let Some((cursor_seq, cursor_gen)) = advance_cursor {
            match tx.savepoint() {
                Ok(mut sp) => {
                    match Self::set_agent_shim_cursor_for_generation_in_tx(
                        &sp, agent_id, cursor_gen, cursor_seq,
                    ) {
                        Ok(adv) => match sp.commit() {
                            Ok(()) => adv,
                            Err(_) => false,
                        },
                        Err(_) => {
                            let _ = sp.rollback();
                            let _ = sp.commit();
                            false
                        }
                    }
                }
                Err(_) => false,
            }
        } else {
            false
        };
        tx.commit()?;
        Ok((Some(ev), mutated, cursor_advanced))
    }
    pub(crate) fn append_timeline_event_in_tx(
        &self,
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        payload: TimelinePayload,
    ) -> Result<(TimelineEvent, bool), StoreError> {
        self.append_timeline_event_in_tx_with_shim_source(
            tx, agent_id, epoch, turn_id, payload, None,
        )
    }
    pub(crate) fn append_timeline_event_in_tx_with_shim_source(
        &self,
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        mut payload: TimelinePayload,
        shim_source: Option<(u64, &str)>,
    ) -> Result<(TimelineEvent, bool), StoreError> {
        let incoming_shim_seq = shim_source.map(|(s, _)| s).unwrap_or(0);
        let (mut effective_shim_seq, mut effective_shim_gen) = shim_source
            .map(|(s, g)| (s, g.to_string()))
            .unwrap_or_else(|| (0, String::new()));
        let mut effective_first_shim_seq = incoming_shim_seq;
        // R28-02: Hard transaction-level invariant — NEVER commit `streaming = false` for an
        // `AssistantMessage` belonging to a turn that still has an unrecovered frame gap persisted
        // in `unrecovered_turn_frame_gaps`!
        if let TimelinePayload::AssistantMessage {
            ref mut streaming, ..
        } = payload
            && !*streaming
            && let Some(tid) = turn_id.map(str::trim).filter(|s| !s.is_empty())
        {
            let has_gap: bool = {
                let mut stmt = tx.prepare_cached(
                    "SELECT 1 FROM unrecovered_turn_frame_gaps
                     WHERE agent_id = ?1 AND turn_id = ?2
                     LIMIT 1",
                )?;
                stmt.query_row(params![agent_id, tid], |_| Ok(true))
                    .optional()?
                    .unwrap_or(false)
            };
            if has_gap {
                *streaming = true;
            }
        }
        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let mut payload_json = serde_json::to_string(&payload)?;
        let event_type = payload_event_type(&payload);
        let ckey = coalesce_key(&payload);
        if let TimelinePayload::PermissionResolved { decision, .. } = &payload {
            self.audit_insert(
                tx,
                "permission",
                "resolve",
                "daemon",
                Some(agent_id),
                decision,
                &serde_json::Value::Null,
            )?;
        }

        if matches!(payload, TimelinePayload::AssistantThinking { .. })
            && let Some(ref key_val) = ckey
        {
            let latest_row: Option<(i64, Option<String>, String, String)> = {
                let mut stmt = tx.prepare_cached(
                    "SELECT seq, coalesce_key, payload_json, timestamp
                     FROM timeline_events
                     WHERE agent_id = ?1
                     ORDER BY seq DESC
                     LIMIT 1",
                )?;
                stmt.query_row(params![agent_id], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
                })
                .optional()?
            };
            if let Some((latest_seq, latest_ckey, latest_json, latest_ts)) = latest_row
                && latest_ckey.as_deref() == Some(key_val.as_str())
                && latest_json == payload_json
            {
                return Ok((
                    TimelineEvent {
                        seq: latest_seq as u64,
                        epoch,
                        agent_id: agent_id.to_string(),
                        turn_id: turn_id.map(ToOwned::to_owned),
                        timestamp: parse_ts(&latest_ts),
                        payload,
                    },
                    false,
                ));
            }
        }

        let mut effective_now_str = now_str.clone();
        let mut effective_ts = now;

        // R20-03: Exact `request_id` idempotency for `PermissionRequest` timeline rows so replaying
        // an already-persisted permission frame (even when `shim_cursor` lagged behind the frame
        // or when hydrated assessment/metadata fields differ) NEVER creates a duplicate row.
        if let TimelinePayload::PermissionRequest {
            request_id: ref incoming_req_id,
            ..
        } = payload
            && !incoming_req_id.is_empty()
        {
            let existing_perm: Option<(i64, u32, Option<String>, String, String)> = {
                let mut stmt = tx.prepare_cached(
                    "SELECT seq, epoch, turn_id, timestamp, payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'permission_request'
                       AND json_extract(payload_json, '$.request_id') = ?2
                     ORDER BY seq DESC
                     LIMIT 1",
                )?;
                stmt.query_row(params![agent_id, incoming_req_id], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)? as u32,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                })
                .optional()?
            };
            if let Some((ex_seq, ex_epoch, ex_tid, ex_ts, ex_json)) = existing_perm {
                let ex_payload =
                    serde_json::from_str::<TimelinePayload>(&ex_json).unwrap_or(payload);
                return Ok((
                    TimelineEvent {
                        seq: ex_seq as u64,
                        epoch: ex_epoch,
                        agent_id: agent_id.to_string(),
                        turn_id: ex_tid.or_else(|| turn_id.map(ToOwned::to_owned)),
                        timestamp: parse_ts(&ex_ts),
                        payload: ex_payload,
                    },
                    false,
                ));
            }
        }

        // R21-04: Exact `request_id` idempotency for `PermissionResolved` so retrying a local
        // atomic commit after a transient SQLite failure NEVER appends a duplicate resolution row.
        if let TimelinePayload::PermissionResolved {
            request_id: ref incoming_req_id,
            ..
        } = payload
            && !incoming_req_id.is_empty()
        {
            let existing_res: Option<(i64, u32, Option<String>, String, String)> = {
                let mut stmt = tx.prepare_cached(
                    "SELECT seq, epoch, turn_id, timestamp, payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'permission_resolved'
                       AND json_extract(payload_json, '$.request_id') = ?2
                     ORDER BY seq DESC
                     LIMIT 1",
                )?;
                stmt.query_row(params![agent_id, incoming_req_id], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)? as u32,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                })
                .optional()?
            };
            if let Some((ex_seq, ex_epoch, ex_tid, ex_ts, ex_json)) = existing_res {
                let ex_payload =
                    serde_json::from_str::<TimelinePayload>(&ex_json).unwrap_or(payload);
                return Ok((
                    TimelineEvent {
                        seq: ex_seq as u64,
                        epoch: ex_epoch,
                        agent_id: agent_id.to_string(),
                        turn_id: ex_tid.or_else(|| turn_id.map(ToOwned::to_owned)),
                        timestamp: parse_ts(&ex_ts),
                        payload: ex_payload,
                    },
                    false,
                ));
            }
        }

        // R19-01: Exact same-frame idempotency for non-coalesced events (e.g. `StatusChanged`,
        // `Notice`, `PermissionRequest`, `QuestionRequest`) when cold reattach replays unconfirmed
        // shim frames > `confirmed_shim_cursor` to recover earlier failed sibling writes.
        //
        // CRITICAL: For `StatusChanged`, ONLY deduplicate against the MOST RECENT `status_changed`
        // row! Matching any historical row at the same `source_shim_seq` would silently swallow a
        // legitimate state cycle such as `Idle@N -> Running@N -> Idle@N` (e.g. clicking Stop before
        // the next stdout frame arrives) and leave `agents.status_json` permanently wedged in
        // `Running`!
        if ckey.is_none() && effective_shim_seq > 0 && !effective_shim_gen.is_empty() {
            if let TimelinePayload::StatusChanged { ref status } = payload {
                struct LatestStatusRow {
                    seq: i64,
                    epoch: u32,
                    turn_id: Option<String>,
                    timestamp: String,
                    source_shim_gen: String,
                    source_shim_seq: i64,
                    payload_json: String,
                }
                let latest_status = {
                    let mut stmt = tx.prepare_cached(
                        "SELECT seq, epoch, turn_id, timestamp, source_shim_gen, source_shim_seq, payload_json
                         FROM timeline_events
                         WHERE agent_id = ?1 AND event_type = 'status_changed'
                         ORDER BY seq DESC
                         LIMIT 1",
                    )?;
                    stmt.query_row(params![agent_id], |r| {
                        Ok(LatestStatusRow {
                            seq: r.get::<_, i64>(0)?,
                            epoch: r.get::<_, i64>(1)? as u32,
                            turn_id: r.get::<_, Option<String>>(2)?,
                            timestamp: r.get::<_, String>(3)?,
                            source_shim_gen: r.get::<_, String>(4)?,
                            source_shim_seq: r.get::<_, i64>(5)?,
                            payload_json: r.get::<_, String>(6)?,
                        })
                    })
                    .optional()?
                };
                if let Some(ex) = latest_status
                    && ex.source_shim_gen == effective_shim_gen
                    && ex.source_shim_seq == effective_shim_seq as i64
                    && ex.payload_json == payload_json
                {
                    let status_json = serde_json::to_string(status)?;
                    tx.execute(
                        "UPDATE agents SET status_json = ?1, updated_at = ?2
                         WHERE agent_id = ?3 AND status_json != ?1",
                        params![status_json, now_str, agent_id],
                    )?;
                    sync_turn_lifecycle_for_status_in_tx(
                        tx,
                        agent_id,
                        status,
                        now.timestamp_millis(),
                        effective_shim_seq,
                        &effective_shim_gen,
                    )?;
                    return Ok((
                        TimelineEvent {
                            seq: ex.seq as u64,
                            epoch: ex.epoch,
                            agent_id: agent_id.to_string(),
                            turn_id: ex.turn_id.or_else(|| turn_id.map(ToOwned::to_owned)),
                            timestamp: parse_ts(&ex.timestamp),
                            payload,
                        },
                        false,
                    ));
                }
            } else if let Some((ex_seq, ex_epoch, ex_tid, ex_ts)) = tx
                .query_row(
                    "SELECT seq, epoch, turn_id, timestamp
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND source_shim_gen = ?2
                       AND source_shim_seq = ?3
                       AND event_type = ?4
                       AND payload_json = ?5
                     ORDER BY seq DESC
                     LIMIT 1",
                    params![
                        agent_id,
                        effective_shim_gen,
                        effective_shim_seq as i64,
                        event_type,
                        payload_json
                    ],
                    |r| {
                        Ok((
                            r.get::<_, i64>(0)?,
                            r.get::<_, i64>(1)? as u32,
                            r.get::<_, Option<String>>(2)?,
                            r.get::<_, String>(3)?,
                        ))
                    },
                )
                .optional()?
            {
                return Ok((
                    TimelineEvent {
                        seq: ex_seq as u64,
                        epoch: ex_epoch,
                        agent_id: agent_id.to_string(),
                        turn_id: ex_tid.or_else(|| turn_id.map(ToOwned::to_owned)),
                        timestamp: parse_ts(&ex_ts),
                        payload,
                    },
                    false,
                ));
            }
        }

        // R16-04 / R19-01 / R20-02 / R21-01: Never let a replayed streaming prefix, duplicate/shorter
        // finalization, or distinct pre-boundary segment overwrite, reopen, shorten, or
        // delete-and-reinsert an already-finalized AssistantMessage or AssistantThinking row for
        // the same turn-scoped `item_id`. Within the SAME segment (`is_pre_boundary == false`, no
        // intervening tool/turn boundary), a strictly longer prefix-preserving finalized completion
        // (`inc_text.starts_with(prev_text) && inc_text.len() > prev_text.len()`) is permitted to
        // heal a prematurely finalized prefix (R21-01) while pre-boundary finalized rows remain
        // strictly immutable across later frames (R20-02).
        let assistant_replay_is_stale_or_duplicate =
            |existing: &TimelinePayload,
             prev_sseq: u64,
             incoming: &TimelinePayload,
             inc_sseq: u64,
             is_pre_boundary: bool| match (existing, incoming) {
                (
                    TimelinePayload::AssistantMessage {
                        streaming: false, ..
                    },
                    TimelinePayload::AssistantMessage {
                        streaming: true, ..
                    },
                ) => true,
                (
                    TimelinePayload::AssistantMessage {
                        text: prev_text,
                        streaming: false,
                        ..
                    },
                    TimelinePayload::AssistantMessage {
                        text: inc_text,
                        streaming: false,
                        ..
                    },
                ) => {
                    prev_text.len() >= inc_text.len()
                        || !inc_text.starts_with(prev_text)
                        || (is_pre_boundary && prev_sseq > 0 && inc_sseq > prev_sseq)
                }
                (
                    TimelinePayload::AssistantMessage {
                        text: prev_text,
                        streaming: true,
                        ..
                    },
                    TimelinePayload::AssistantMessage {
                        text: inc_text,
                        streaming: true,
                        ..
                    },
                ) => prev_text.len() >= inc_text.len() && prev_text.starts_with(inc_text),
                (
                    TimelinePayload::AssistantThinking {
                        text: prev_text, ..
                    },
                    TimelinePayload::AssistantThinking { text: inc_text, .. },
                ) => prev_text.len() >= inc_text.len() && prev_text.starts_with(inc_text),
                _ => false,
            };

        if let Some(ref key_val) = ckey {
            struct SupersededTimelineRow {
                seq: i64,
                epoch: u32,
                turn_id: Option<String>,
                timestamp: String,
                payload_json: String,
                source_shim_seq: u64,
                source_shim_gen: String,
                first_source_shim_seq: u64,
            }
            let boundary_seq = query_coalesce_boundary_seq(tx, None, agent_id, &payload, None)?;
            let superseded_rows: Vec<SupersededTimelineRow> = {
                let mut sel_stmt = tx.prepare_cached(
                    "SELECT seq, epoch, turn_id, timestamp, payload_json, source_shim_seq, source_shim_gen,
                            CASE WHEN first_source_shim_seq > 0 THEN first_source_shim_seq ELSE source_shim_seq END
                     FROM timeline_events
                     WHERE agent_id = ?1 AND seq > ?2 AND coalesce_key = ?3
                     ORDER BY seq ASC",
                )?;
                let rows = sel_stmt.query_map(params![agent_id, boundary_seq, key_val], |r| {
                    Ok(SupersededTimelineRow {
                        seq: r.get::<_, i64>(0)?,
                        epoch: r.get::<_, i64>(1)? as u32,
                        turn_id: r.get::<_, Option<String>>(2)?,
                        timestamp: r.get::<_, String>(3)?,
                        payload_json: r.get::<_, String>(4)?,
                        source_shim_seq: r.get::<_, i64>(5)?.max(0) as u64,
                        source_shim_gen: r.get::<_, String>(6)?,
                        first_source_shim_seq: r.get::<_, i64>(7)?.max(0) as u64,
                    })
                })?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            let superseded_seqs: Vec<i64> = superseded_rows.iter().map(|row| row.seq).collect();
            for row in &superseded_rows {
                if row.source_shim_seq > effective_shim_seq
                    && (effective_shim_gen.is_empty() || effective_shim_gen == row.source_shim_gen)
                {
                    effective_shim_seq = row.source_shim_seq;
                    if effective_shim_gen.is_empty() {
                        effective_shim_gen = row.source_shim_gen.clone();
                    }
                }
                if row.first_source_shim_seq > 0
                    && (effective_shim_gen.is_empty()
                        || row.source_shim_gen.is_empty()
                        || effective_shim_gen == row.source_shim_gen)
                {
                    effective_first_shim_seq = if effective_first_shim_seq == 0 {
                        row.first_source_shim_seq
                    } else {
                        effective_first_shim_seq.min(row.first_source_shim_seq)
                    };
                }
            }
            let is_turn_scoped_late_finalization = match &payload {
                TimelinePayload::AssistantMessage { item_id, .. }
                | TimelinePayload::AssistantThinking { item_id, .. } => {
                    !item_id.is_empty() && !is_legacy_shared_item_id(item_id)
                }
                TimelinePayload::ToolCall { call_id, .. } => !call_id.is_empty(),
                _ => false,
            };
            // R16-04 / R19-01: Never let a delayed streaming prefix or idempotent historical
            // replay overwrite, reopen, or duplicate an already-finalized or strictly longer
            // prefix-preserving AssistantMessage / AssistantThinking row for the same item/turn.
            if is_turn_scoped_late_finalization
                && matches!(
                    payload,
                    TimelinePayload::AssistantMessage { .. }
                        | TimelinePayload::AssistantThinking { .. }
                )
                && let Some(prev_row) = superseded_rows.last()
                && let Ok(prev_payload) =
                    serde_json::from_str::<TimelinePayload>(&prev_row.payload_json)
                && match (prev_row.turn_id.as_deref(), turn_id) {
                    (Some(et), Some(it)) => et == it,
                    _ => true,
                }
                && assistant_replay_is_stale_or_duplicate(
                    &prev_payload,
                    prev_row.source_shim_seq,
                    &payload,
                    incoming_shim_seq,
                    false,
                )
            {
                return Ok((
                    TimelineEvent {
                        seq: prev_row.seq as u64,
                        epoch: prev_row.epoch,
                        agent_id: agent_id.to_string(),
                        turn_id: prev_row
                            .turn_id
                            .clone()
                            .or_else(|| turn_id.map(ToOwned::to_owned)),
                        timestamp: parse_ts(&prev_row.timestamp),
                        payload: prev_payload,
                    },
                    false,
                ));
            }
            if is_turn_scoped_late_finalization && boundary_seq > 0 && superseded_seqs.is_empty() {
                let existing_pre_boundary: Option<(i64, u32, Option<String>, String, String, u64)> = {
                    let mut stmt = tx.prepare_cached(
                        "SELECT seq, epoch, turn_id, timestamp, payload_json, source_shim_seq
                         FROM timeline_events
                         WHERE agent_id = ?1 AND seq <= ?2 AND coalesce_key = ?3 AND event_type = ?4
                         ORDER BY seq DESC
                         LIMIT 1",
                    )?;
                    stmt.query_row(params![agent_id, boundary_seq, key_val, event_type], |r| {
                        Ok((
                            r.get::<_, i64>(0)?,
                            r.get::<_, i64>(1)? as u32,
                            r.get::<_, Option<String>>(2)?,
                            r.get::<_, String>(3)?,
                            r.get::<_, String>(4)?,
                            r.get::<_, i64>(5)?.max(0) as u64,
                        ))
                    })
                    .optional()?
                };
                if let Some((
                    existing_seq,
                    existing_epoch,
                    existing_turn_id,
                    existing_ts,
                    existing_json,
                    existing_source_shim_seq,
                )) = existing_pre_boundary
                {
                    let turns_compatible = match (existing_turn_id.as_deref(), turn_id) {
                        (Some(existing_tid), Some(incoming_tid)) => existing_tid == incoming_tid,
                        _ => true,
                    };
                    if turns_compatible {
                        if let Ok(prev_payload) =
                            serde_json::from_str::<TimelinePayload>(&existing_json)
                        {
                            if matches!(
                                payload,
                                TimelinePayload::AssistantMessage { .. }
                                    | TimelinePayload::AssistantThinking { .. }
                            ) && assistant_replay_is_stale_or_duplicate(
                                &prev_payload,
                                existing_source_shim_seq,
                                &payload,
                                incoming_shim_seq,
                                true,
                            ) {
                                return Ok((
                                    TimelineEvent {
                                        seq: existing_seq as u64,
                                        epoch: existing_epoch,
                                        agent_id: agent_id.to_string(),
                                        turn_id: existing_turn_id
                                            .or_else(|| turn_id.map(ToOwned::to_owned)),
                                        timestamp: parse_ts(&existing_ts),
                                        payload: prev_payload,
                                    },
                                    false,
                                ));
                            }
                            if matches!(payload, TimelinePayload::ToolCall { .. }) {
                                payload =
                                    orbit_protocol::merge_tool_call_payload(prev_payload, payload);
                                payload_json = serde_json::to_string(&payload)?;
                            }
                        }
                        if existing_json == payload_json {
                            return Ok((
                                TimelineEvent {
                                    seq: existing_seq as u64,
                                    epoch: existing_epoch,
                                    agent_id: agent_id.to_string(),
                                    turn_id: existing_turn_id
                                        .or_else(|| turn_id.map(ToOwned::to_owned)),
                                    timestamp: parse_ts(&existing_ts),
                                    payload,
                                },
                                false,
                            ));
                        }
                        search::delete_daemon_fts_by_seqs(tx, &[existing_seq])?;
                        tx.execute(
                            "UPDATE timeline_events
                             SET payload_json = ?1,
                                 source_shim_seq = MAX(source_shim_seq, ?2),
                                 source_shim_gen = CASE WHEN ?3 != '' THEN ?3 ELSE source_shim_gen END,
                                 first_source_shim_seq = CASE
                                     WHEN first_source_shim_seq > 0 THEN first_source_shim_seq
                                     WHEN source_shim_seq > 0 THEN source_shim_seq
                                     ELSE ?5
                                 END
                             WHERE seq = ?4",
                            params![
                                payload_json,
                                effective_shim_seq as i64,
                                effective_shim_gen,
                                existing_seq,
                                effective_first_shim_seq as i64
                            ],
                        )?;
                        search::sync_daemon_fts_insert(tx, existing_seq, agent_id, &payload)?;
                        sync_provider_bg_task_for_tool_call_in_tx(
                            tx,
                            agent_id,
                            existing_turn_id.as_deref().or(turn_id),
                            &payload,
                            now.timestamp_millis(),
                        )?;
                        tx.execute(
                            "UPDATE agents
                             SET timeline_epoch = timeline_epoch + 1, updated_at = ?1
                             WHERE agent_id = ?2",
                            params![now_str, agent_id],
                        )?;
                        return Ok((
                            TimelineEvent {
                                seq: existing_seq as u64,
                                epoch: existing_epoch,
                                agent_id: agent_id.to_string(),
                                turn_id: existing_turn_id
                                    .or_else(|| turn_id.map(ToOwned::to_owned)),
                                timestamp: parse_ts(&existing_ts),
                                payload,
                            },
                            true,
                        ));
                    }
                }
            }
            if matches!(payload, TimelinePayload::ToolCall { .. })
                && let Some(earliest_row) = superseded_rows.first()
            {
                effective_now_str = earliest_row.timestamp.clone();
                effective_ts = parse_ts(&earliest_row.timestamp);
                for prev_row in &superseded_rows {
                    if let Ok(prev_payload) =
                        serde_json::from_str::<TimelinePayload>(&prev_row.payload_json)
                    {
                        payload = orbit_protocol::merge_tool_call_payload(prev_payload, payload);
                    }
                }
                payload_json = serde_json::to_string(&payload)?;
                if superseded_rows.len() == 1 && earliest_row.payload_json == payload_json {
                    return Ok((
                        TimelineEvent {
                            seq: earliest_row.seq as u64,
                            epoch: earliest_row.epoch,
                            agent_id: agent_id.to_string(),
                            turn_id: earliest_row
                                .turn_id
                                .clone()
                                .or_else(|| turn_id.map(ToOwned::to_owned)),
                            timestamp: effective_ts,
                            payload,
                        },
                        false,
                    ));
                }
            }
            // R33-02 defense-in-depth: NEVER delete/re-insert (move `seq`) an already-published
            // open `streaming == true` AssistantMessage belonging to a turn that currently has a
            // persisted `unrecovered_turn_frame_gaps` row! Update it in place (preserving its
            // exact published `seq`) whenever new streaming bytes legitimately arrive during
            // initial degraded recovery, and leave no-op replays untouched above.
            if matches!(
                payload,
                TimelinePayload::AssistantMessage {
                    streaming: true,
                    ..
                }
            ) && superseded_rows.len() == 1
                && let Some(existing_open) = superseded_rows.first()
                && let Ok(TimelinePayload::AssistantMessage {
                    streaming: true, ..
                }) = serde_json::from_str::<TimelinePayload>(&existing_open.payload_json)
                && let Some(gap_tid) = existing_open.turn_id.as_deref().or(turn_id)
                && !gap_tid.trim().is_empty()
                && tx
                    .query_row(
                        "SELECT 1 FROM unrecovered_turn_frame_gaps
                         WHERE agent_id = ?1 AND turn_id = ?2
                         LIMIT 1",
                        params![agent_id, gap_tid],
                        |_| Ok(true),
                    )
                    .optional()?
                    .unwrap_or(false)
            {
                let ex_seq = existing_open.seq;
                let ex_epoch = existing_open.epoch;
                let ex_ts = existing_open.timestamp.clone();
                if existing_open.payload_json == payload_json {
                    return Ok((
                        TimelineEvent {
                            seq: ex_seq as u64,
                            epoch: ex_epoch,
                            agent_id: agent_id.to_string(),
                            turn_id: existing_open
                                .turn_id
                                .clone()
                                .or_else(|| turn_id.map(ToOwned::to_owned)),
                            timestamp: parse_ts(&ex_ts),
                            payload,
                        },
                        false,
                    ));
                }
                tx.execute(
                    "UPDATE timeline_events
                     SET payload_json = ?1,
                         source_shim_seq = MAX(source_shim_seq, ?2),
                         source_shim_gen = CASE WHEN ?3 != '' THEN ?3 ELSE source_shim_gen END,
                         first_source_shim_seq = CASE
                             WHEN first_source_shim_seq > 0 THEN first_source_shim_seq
                             WHEN source_shim_seq > 0 THEN source_shim_seq
                             ELSE ?5
                         END
                     WHERE seq = ?4",
                    params![
                        payload_json,
                        effective_shim_seq as i64,
                        effective_shim_gen,
                        ex_seq,
                        effective_first_shim_seq as i64
                    ],
                )?;
                // Streaming `AssistantMessage` (`streaming: true`) rows are never inserted into
                // `timeline_events_fts`, so in-place gap-fence updates require no FTS5 mutation.
                tx.execute(
                    "UPDATE agents
                     SET timeline_epoch = timeline_epoch + 1, updated_at = ?1
                     WHERE agent_id = ?2",
                    params![now_str, agent_id],
                )?;
                return Ok((
                    TimelineEvent {
                        seq: ex_seq as u64,
                        epoch: ex_epoch,
                        agent_id: agent_id.to_string(),
                        turn_id: existing_open
                            .turn_id
                            .clone()
                            .or_else(|| turn_id.map(ToOwned::to_owned)),
                        timestamp: parse_ts(&ex_ts),
                        payload,
                    },
                    true,
                ));
            }
            if !superseded_seqs.is_empty() {
                let fts_superseded_seqs: Vec<i64> = superseded_rows
                    .iter()
                    .filter(|row| {
                        // Unindexed `AssistantThinking` and `streaming: true` `AssistantMessage`
                        // chunks never exist in `timeline_events_fts`.
                        !matches!(
                            serde_json::from_str::<TimelinePayload>(&row.payload_json).ok(),
                            Some(
                                TimelinePayload::AssistantThinking { .. }
                                    | TimelinePayload::AssistantMessage {
                                        streaming: true,
                                        ..
                                    }
                            )
                        )
                    })
                    .map(|row| row.seq)
                    .collect();
                if !fts_superseded_seqs.is_empty() {
                    search::delete_daemon_fts_by_seqs(tx, &fts_superseded_seqs)?;
                }
                {
                    let mut del_stmt = tx.prepare_cached(
                        "DELETE FROM timeline_events WHERE agent_id = ?1 AND seq > ?2 AND coalesce_key = ?3",
                    )?;
                    del_stmt.execute(params![agent_id, boundary_seq, key_val])?;
                }
            }
        }

        patch_agent_message_delivery_in_table(tx, None, agent_id, &payload)?;

        {
            let mut ins_stmt = tx.prepare_cached(
                "INSERT INTO timeline_events (
                     epoch, agent_id, turn_id, timestamp, payload_json, event_type, coalesce_key,
                     source_shim_seq, source_shim_gen, first_source_shim_seq
                 )
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            )?;
            ins_stmt.execute(params![
                epoch,
                agent_id,
                turn_id,
                effective_now_str,
                payload_json,
                event_type,
                ckey.as_deref(),
                effective_shim_seq as i64,
                effective_shim_gen,
                effective_first_shim_seq as i64
            ])?;
        }
        let seq = tx.last_insert_rowid() as u64;
        search::sync_daemon_fts_insert(tx, seq as i64, agent_id, &payload)?;
        sync_provider_bg_task_for_tool_call_in_tx(
            tx,
            agent_id,
            turn_id,
            &payload,
            now.timestamp_millis(),
        )?;

        if let TimelinePayload::StatusChanged { ref status } = payload {
            let status_json = serde_json::to_string(status)?;
            let mut upd_stmt = tx.prepare_cached(
                "UPDATE agents SET latest_seq = ?1, status_json = ?2, updated_at = ?3 WHERE agent_id = ?4",
            )?;
            upd_stmt.execute(params![seq as i64, status_json, now_str, agent_id])?;
            sync_turn_lifecycle_for_status_in_tx(
                tx,
                agent_id,
                status,
                now.timestamp_millis(),
                effective_shim_seq,
                &effective_shim_gen,
            )?;
        } else {
            let mut upd_stmt = tx.prepare_cached(
                "UPDATE agents SET latest_seq = ?1, updated_at = ?2 WHERE agent_id = ?3",
            )?;
            upd_stmt.execute(params![seq as i64, now_str, agent_id])?;
        }

        Ok((
            TimelineEvent {
                seq,
                epoch,
                agent_id: agent_id.to_string(),
                turn_id: turn_id.map(ToOwned::to_owned),
                timestamp: effective_ts,
                payload,
            },
            true,
        ))
    }
    /// Returns true if a `UserPrompt` with `message_id` is already persisted for `agent_id`.
    pub fn has_user_prompt_message_id(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        Ok(find_user_prompt_by_message_id_conn(&conn, agent_id, message_id)?.is_some())
    }
    /// If a `UserPrompt` with `message_id` is already persisted for `agent_id`, returns
    /// `Some(turn_id)` so redelivery can preserve the original turn correlation; returns `None`
    /// if no matching `UserPrompt` exists.
    pub fn find_user_prompt_turn_id(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<Option<Option<String>>, StoreError> {
        let conn = self.read_conn()?;
        Ok(
            find_user_prompt_by_message_id_conn(&conn, agent_id, message_id)?
                .map(|(turn_id, _, _, _)| turn_id),
        )
    }
    /// Returns true if `timeline_events` already contains any event attributed to `(agent_id, turn_id)`,
    /// providing durable receipt evidence that the driver received and processed `turn_id` (R8-01).
    pub fn has_timeline_event_for_turn(
        &self,
        agent_id: &str,
        turn_id: &str,
    ) -> Result<bool, StoreError> {
        if turn_id.trim().is_empty() {
            return Ok(false);
        }
        let conn = self.read_conn()?;
        let found: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM timeline_events WHERE agent_id = ?1 AND turn_id = ?2 LIMIT 1",
                params![agent_id, turn_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(found.is_some())
    }
    /// Rolls back a just-persisted, unbroadcast `UserPrompt` timeline event (and its FTS5 entry,
    /// checkpoint, and `latest_seq`/`read_seq` advance) when protective dispatch discovers the
    /// driver channel closed before delivering `DriverCommand::SendPrompt`, preventing orphaned
    /// or duplicate user prompts and stale search hits (R3-04 / R4-04).
    pub fn rollback_unbroadcast_user_prompt(
        &self,
        agent_id: &str,
        prompt_seq: u64,
        prev_latest_seq: u64,
        prev_read_seq: u64,
    ) -> Result<(), StoreError> {
        let seq_i64 = i64::try_from(prompt_seq)
            .map_err(|_| StoreError::InvalidArgument("prompt_seq exceeds i64".into()))?;
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        search::delete_daemon_fts_by_seqs(&tx, &[seq_i64])?;
        tx.execute(
            "DELETE FROM timeline_events
             WHERE agent_id = ?1 AND seq = ?2 AND event_type = 'user_prompt'",
            params![agent_id, seq_i64],
        )?;
        tx.execute(
            "DELETE FROM turn_checkpoints WHERE agent_id = ?1 AND prompt_seq = ?2",
            params![agent_id, seq_i64],
        )?;
        let max_remaining: i64 = tx.query_row(
            "SELECT COALESCE(MAX(seq), 0) FROM timeline_events WHERE agent_id = ?1",
            params![agent_id],
            |r| r.get(0),
        )?;
        let restored_latest = max_remaining.max(prev_latest_seq.min(i64::MAX as u64) as i64);
        let restored_read = prev_read_seq.min(i64::MAX as u64) as i64;
        tx.execute(
            "UPDATE agents
             SET latest_seq = CASE WHEN latest_seq = ?1 THEN ?2 ELSE latest_seq END,
                 read_seq = CASE WHEN read_seq = ?1 THEN ?3 ELSE read_seq END,
                 updated_at = ?4
             WHERE agent_id = ?5",
            params![
                seq_i64,
                restored_latest,
                restored_read,
                Utc::now().to_rfc3339(),
                agent_id,
            ],
        )?;
        tx.commit()?;
        Ok(())
    }
    /// Returns all persisted `ToolCall` entries for `agent_id` (both foreground and background)
    /// whose latest chronological status in `timeline_events` is still `ToolCallStatus::Running`.
    pub fn list_open_running_tool_calls(
        &self,
        agent_id: &str,
    ) -> Result<Vec<(String, ToolCallDetail, Option<BackgroundTaskInfo>)>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT seq, payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type = 'tool_call'
             ORDER BY seq ASC",
        )?;
        let rows = stmt.query_map(params![agent_id], |r| {
            Ok((r.get::<_, i64>(0)? as u64, r.get::<_, String>(1)?))
        })?;

        let mut open_by_call: HashMap<String, (u64, ToolCallDetail, Option<BackgroundTaskInfo>)> =
            HashMap::new();
        let mut finished_task_ids: HashSet<String> = HashSet::new();

        for row in rows {
            let (seq, payload_str) = row?;
            let Ok(TimelinePayload::ToolCall {
                call_id,
                status,
                detail,
                background_task,
            }) = serde_json::from_str::<TimelinePayload>(&payload_str)
            else {
                continue;
            };
            if status == ToolCallStatus::Running {
                let already_finished = background_task
                    .as_ref()
                    .and_then(|bg| bg.task_id.as_deref())
                    .filter(|s| !s.is_empty())
                    .is_some_and(|tid| finished_task_ids.contains(tid));
                if !already_finished {
                    open_by_call.insert(call_id, (seq, detail, background_task));
                }
            } else {
                open_by_call.remove(&call_id);
                if let Some(tid) = background_task
                    .as_ref()
                    .and_then(|b| b.task_id.as_deref())
                    .filter(|s| !s.is_empty())
                {
                    finished_task_ids.insert(tid.to_string());
                    open_by_call.retain(|_, (_, _, bg)| {
                        bg.as_ref().and_then(|b| b.task_id.as_deref()) != Some(tid)
                    });
                }
            }
        }

        let mut out: Vec<(u64, String, ToolCallDetail, Option<BackgroundTaskInfo>)> = open_by_call
            .into_iter()
            .map(|(cid, (seq, det, bg))| (seq, cid, det, bg))
            .collect();
        out.sort_by_key(|(seq, _, _, _)| *seq);
        Ok(out
            .into_iter()
            .map(|(_, cid, det, bg)| (cid, det, bg))
            .collect())
    }
    /// Returns all persisted background-task `ToolCall` entries for `agent_id` whose latest
    /// chronological status in `timeline_events` is still `ToolCallStatus::Running`.
    pub fn list_running_background_tool_calls(
        &self,
        agent_id: &str,
    ) -> Result<Vec<(String, ToolCallDetail, BackgroundTaskInfo)>, StoreError> {
        Ok(self
            .list_open_running_tool_calls(agent_id)?
            .into_iter()
            .filter_map(|(cid, det, bg)| bg.map(|info| (cid, det, info)))
            .collect())
    }
    /// Returns `(unresolved_permission_ids, unresolved_question_ids)` in chronological insertion
    /// order for `agent_id` by scanning persisted permission/question request & resolution rows.
    /// Used during daemon startup recovery, unexpected driver teardown, and cancellation so
    /// orphaned HITL gates are always settled even when in-memory daemon maps are empty.
    pub fn list_unresolved_timeline_gates(
        &self,
        agent_id: &str,
    ) -> Result<(Vec<String>, Vec<String>), StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type IN (
                    'permission_request',
                    'permission_resolved',
                    'question_request',
                    'question_resolved'
               )
             ORDER BY seq ASC",
        )?;
        let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;

        let mut open_perms: Vec<String> = Vec::new();
        let mut open_questions: Vec<String> = Vec::new();
        for row in rows {
            let payload_str = row?;
            let Ok(payload) = serde_json::from_str::<TimelinePayload>(&payload_str) else {
                continue;
            };
            match payload {
                TimelinePayload::PermissionRequest { request_id, .. } => {
                    if !open_perms.iter().any(|id| id == &request_id) {
                        open_perms.push(request_id);
                    }
                }
                TimelinePayload::PermissionResolved { request_id, .. } => {
                    open_perms.retain(|id| id != &request_id);
                }
                TimelinePayload::QuestionRequest { request_id, .. } => {
                    if !open_questions.iter().any(|id| id == &request_id) {
                        open_questions.push(request_id);
                    }
                }
                TimelinePayload::QuestionResolved { request_id, .. } => {
                    open_questions.retain(|id| id != &request_id);
                }
                _ => {}
            }
        }
        Ok((open_perms, open_questions))
    }
    /// Reconcile stale historical `ToolCallStatus::Running` rows in place (preserving their
    /// original chronological `seq`) and bump `agents.timeline_epoch` when rows change so all
    /// connected clients refresh their replicas cleanly without appending cards to the latest turn.
    pub fn settle_timeline_tool_calls_in_place(
        &self,
        agent_id: &str,
        settlements: &[(String, ToolCallStatus)],
    ) -> Result<usize, StoreError> {
        self.settle_timeline_tool_calls_in_place_inner(agent_id, settlements, None)
    }
    /// Transactional replay variant of `settle_timeline_tool_calls_in_place` committing in-place
    /// settlement + `timeline_epoch` bump + `pending_turn_replay_checkpoints` in ONE SQLite tx
    /// (R11-04).
    #[allow(clippy::too_many_arguments)]
    pub fn settle_timeline_tool_calls_in_place_with_replay_checkpoint(
        &self,
        agent_id: &str,
        settlements: &[(String, ToolCallStatus)],
        message_id: &str,
        checkpoint_turn_id: &str,
        spill_index: u64,
        next_byte_offset: u64,
    ) -> Result<usize, StoreError> {
        self.settle_timeline_tool_calls_in_place_inner(
            agent_id,
            settlements,
            Some((
                message_id,
                checkpoint_turn_id,
                spill_index,
                next_byte_offset,
            )),
        )
    }
    fn settle_timeline_tool_calls_in_place_inner(
        &self,
        agent_id: &str,
        settlements: &[(String, ToolCallStatus)],
        replay_cp: Option<(&str, &str, u64, u64)>,
    ) -> Result<usize, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if let Some((cp_msg_id, _, spill_index, _)) = replay_cp
            && Self::replay_checkpoint_already_committed_in_tx(
                &tx,
                agent_id,
                cp_msg_id,
                spill_index,
            )?
        {
            tx.commit()?;
            return Ok(0);
        }
        if settlements.is_empty() {
            Self::upsert_replay_checkpoint_in_tx(&tx, agent_id, replay_cp)?;
            tx.commit()?;
            return Ok(0);
        }
        let target_map: HashMap<&str, ToolCallStatus> = settlements
            .iter()
            .map(|(cid, st)| (cid.as_str(), *st))
            .collect();

        let mut pending_updates: Vec<(i64, String)> = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT seq, payload_json
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND event_type = 'tool_call'
                   AND payload_json LIKE '%\"status\":\"running\"%'",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| {
                Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
            })?;
            for row in rows {
                let (seq, payload_str) = row?;
                if let Ok(TimelinePayload::ToolCall {
                    call_id,
                    status: ToolCallStatus::Running,
                    detail,
                    background_task,
                }) = serde_json::from_str::<TimelinePayload>(&payload_str)
                    && let Some(&final_status) = target_map.get(call_id.as_str())
                {
                    let updated_payload = TimelinePayload::ToolCall {
                        call_id,
                        status: final_status,
                        detail,
                        background_task,
                    };
                    let updated_json = serde_json::to_string(&updated_payload)?;
                    pending_updates.push((seq, updated_json));
                }
            }
        }

        let updated_count = pending_updates.len();
        for (seq, updated_json) in pending_updates {
            tx.execute(
                "UPDATE timeline_events SET payload_json = ?1 WHERE seq = ?2",
                params![updated_json, seq],
            )?;
        }

        let now_ms = Utc::now().timestamp_millis();
        for (cid, final_status) in settlements {
            if *final_status != ToolCallStatus::Running && !cid.trim().is_empty() {
                tx.execute(
                    "UPDATE provider_bg_tasks
                     SET ended_at_ms = ?1
                     WHERE agent_id = ?2 AND call_id = ?3 AND ended_at_ms IS NULL",
                    params![now_ms, agent_id, cid.trim()],
                )?;
            }
        }

        if updated_count > 0 {
            let now_str = Utc::now().to_rfc3339();
            tx.execute(
                "UPDATE agents
                 SET timeline_epoch = timeline_epoch + 1, updated_at = ?1
                 WHERE agent_id = ?2",
                params![now_str, agent_id],
            )?;
        }

        Self::upsert_replay_checkpoint_in_tx(&tx, agent_id, replay_cp)?;
        tx.commit()?;
        Ok(updated_count)
    }
    /// Read a contiguous slice of timeline events matching a prepared query and byte/count limits.
    pub(crate) fn collect_timeline_rows_budgeted<'a, P>(
        stmt: &mut rusqlite::Statement<'a>,
        params: P,
        limit: usize,
        max_bytes: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError>
    where
        P: rusqlite::Params,
    {
        let mut events = Vec::new();
        let mut approx_bytes: usize = 0;
        let mut has_more = false;
        let rows = stmt.query_map(params, |row| {
            let seq = row.get::<_, i64>(0)? as u64;
            let epoch = row.get::<_, u32>(1)?;
            let ag_id: String = row.get(2)?;
            let turn_id: Option<String> = row.get(3)?;
            let ts_str: String = row.get(4)?;
            let payload_str: String = row.get(5)?;
            Ok((seq, epoch, ag_id, turn_id, ts_str, payload_str))
        })?;

        for row in rows {
            let (seq, epoch, ag_id, turn_id, ts_str, payload_str) = row?;
            let row_bytes = payload_str.len().saturating_add(128);
            if events.len() >= limit
                || (!events.is_empty() && approx_bytes.saturating_add(row_bytes) > max_bytes)
            {
                has_more = true;
                break;
            }
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&payload_str) {
                approx_bytes = approx_bytes.saturating_add(row_bytes);
                events.push(TimelineEvent {
                    seq,
                    epoch,
                    agent_id: ag_id,
                    turn_id,
                    timestamp: parse_ts(&ts_str),
                    payload,
                });
            }
        }
        Ok((events, has_more))
    }
    /// Instant incremental catch-up query (`seq > since_seq`) for Daemon timelines.
    pub fn fetch_timeline_since(
        &self,
        agent_id: &str,
        since_seq: u64,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        self.fetch_timeline_since_budgeted(agent_id, since_seq, limit, usize::MAX)
    }
    /// Return the latest non-empty `AssistantMessage` text for `agent_id` by scanning from the
    /// newest timeline sequence downward (works even when timelines exceed 500+ events).
    pub fn latest_assistant_message(&self, agent_id: &str) -> Result<Option<String>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type = 'assistant_message'
             ORDER BY seq DESC
             LIMIT 200",
        )?;
        let mut rows = stmt.query(params![agent_id])?;
        while let Some(row) = rows.next()? {
            let payload_json: String = row.get(0)?;
            if let Ok(TimelinePayload::AssistantMessage { text, .. }) =
                serde_json::from_str::<TimelinePayload>(&payload_json)
            {
                let trimmed = text.trim();
                if !trimmed.is_empty() {
                    return Ok(Some(trimmed.to_string()));
                }
            }
        }
        Ok(None)
    }
    /// Fetch timeline events strictly after `since_seq` bounded by both event count and an
    /// approximate uncompressed JSON byte budget (`max_bytes`), always yielding at least one event
    /// when any exist so oversized single events never stall catchup pagination.
    pub fn fetch_timeline_since_budgeted(
        &self,
        agent_id: &str,
        since_seq: u64,
        limit: usize,
        max_bytes: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        let conn = self.read_conn()?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM timeline_events
             WHERE agent_id = ?1 AND seq > ?2
             ORDER BY seq ASC
             LIMIT ?3",
        )?;

        Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id, since_seq as i64, fetch_limit],
            limit,
            max_bytes,
        )
    }
    /// Read user-prompt and visible direct-agent-dispatch anchors in chronological order.
    pub fn fetch_timeline_outline_prompts(
        &self,
        agent_id: &str,
    ) -> Result<Vec<TimelineOutlinePrompt>, StoreError> {
        let conn = self.read_conn()?;
        let (session_kind, routed_by_agent_id) =
            Self::resolve_agent_outline_session(&conn, agent_id)?;
        let mut stmt = conn.prepare_cached(
            "SELECT seq, payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'user_prompt'
             UNION ALL
             SELECT seq, payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'agent_message'
             ORDER BY seq ASC",
        )?;
        Self::collect_outline_prompts(
            &mut stmt,
            params![agent_id],
            session_kind,
            routed_by_agent_id.as_deref(),
        )
    }
    pub fn has_prompt_history(&self, agent_id: &str) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        Ok(conn.query_row("SELECT EXISTS(SELECT 1 FROM timeline_events WHERE agent_id=?1 AND event_type IN ('user_prompt','agent_message'))",
            [agent_id], |row| row.get(0))?)
    }
    fn resolve_agent_outline_session(
        conn: &Connection,
        agent_id: &str,
    ) -> Result<(orbit_protocol::AgentMessageSessionKind, Option<String>), StoreError> {
        let row: Option<(i64, Option<String>, Option<String>)> = conn
            .query_row(
                "SELECT background, parent_agent_id, labels_json FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        let Some((bg, parent_agent_id, labels_json)) = row else {
            return Ok((
                orbit_protocol::AgentMessageSessionKind::PrimaryConversation,
                None,
            ));
        };
        let labels: HashMap<String, String> = labels_json
            .as_deref()
            .and_then(|raw| serde_json::from_str(raw).ok())
            .unwrap_or_default();
        let tier =
            orbit_protocol::resolve_session_tier(bg != 0, parent_agent_id.as_deref(), &labels);
        let routed_by = labels
            .get(orbit_protocol::LABEL_ROUTED_BY_AGENT)
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        Ok((
            orbit_protocol::AgentMessageSessionKind::from_session_tier(tier),
            routed_by,
        ))
    }
    pub(crate) fn collect_outline_prompts<P: rusqlite::Params>(
        stmt: &mut rusqlite::CachedStatement<'_>,
        query_params: P,
        session_kind: orbit_protocol::AgentMessageSessionKind,
        routed_by_agent_id: Option<&str>,
    ) -> Result<Vec<TimelineOutlinePrompt>, StoreError> {
        let mut rows = stmt.query(query_params)?;
        let mut prompts = Vec::new();
        while let Some(row) = rows.next()? {
            let seq = u64::try_from(row.get::<_, i64>(0)?).unwrap_or(0);
            if seq == 0 {
                continue;
            }
            let json = row.get_ref(1)?.as_str().map_err(rusqlite::Error::from)?;
            let maybe_prompt = match serde_json::from_str::<TimelinePayload>(json) {
                Ok(TimelinePayload::UserPrompt { text, badges, .. }) => {
                    TimelineOutlinePrompt::from_user_prompt(seq, &text, &badges)
                }
                Ok(TimelinePayload::AgentMessage {
                    kind,
                    source_agent_id,
                    source_title,
                    event,
                    text,
                    permission_context,
                    ..
                }) => {
                    let source_is_router = routed_by_agent_id.is_some()
                        && source_agent_id.as_deref() == routed_by_agent_id;
                    TimelineOutlinePrompt::from_agent_message_in_session(
                        seq,
                        kind,
                        &text,
                        event.as_deref(),
                        source_agent_id.as_deref(),
                        source_title.as_deref(),
                        permission_context.is_some(),
                        session_kind,
                        source_is_router,
                    )
                }
                _ => None,
            };
            if let Some(prompt) = maybe_prompt {
                prompts.push(prompt);
            }
        }
        Ok(prompts)
    }
    /// Fetch the newest timeline events (tail-first) for `agent_id`, bounded by `limit` and
    /// `max_bytes`, returning `(ascending_events, has_older)`.
    pub fn fetch_timeline_tail_budgeted(
        &self,
        agent_id: &str,
        limit: usize,
        max_bytes: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        self.fetch_timeline_tail_since_budgeted(agent_id, 0, limit, max_bytes)
    }

    /// Fetch the newest events for `agent_id` strictly after `since_seq`. The count and byte
    /// budgets are applied from the newest event backward. Returns events in ascending order
    /// and whether earlier events in the requested range remain.
    pub fn fetch_timeline_tail_since_budgeted(
        &self,
        agent_id: &str,
        since_seq: u64,
        limit: usize,
        max_bytes: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        let since_i64 = i64::try_from(since_seq)
            .map_err(|_| StoreError::InvalidArgument("since_seq exceeds i64".into()))?;
        let limit = limit.max(1);
        let conn = self.read_conn()?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM timeline_events
             WHERE agent_id = ?1 AND seq > ?2
             ORDER BY seq DESC
             LIMIT ?3",
        )?;
        let (mut events, has_older) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id, since_i64, fetch_limit],
            limit,
            max_bytes,
        )?;
        events.reverse();
        Ok((events, has_older))
    }
    /// Fetch the newest `limit` timeline events (tail-first) in ascending `seq` order along with
    /// the total count of persisted timeline events for `agent_id`.
    pub fn fetch_timeline_tail(
        &self,
        agent_id: &str,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, usize), StoreError> {
        let (events, _) = self.fetch_timeline_tail_budgeted(agent_id, limit, usize::MAX)?;
        let conn = self.read_conn()?;
        let total_i64: i64 = conn.query_row(
            "SELECT COUNT(*) FROM timeline_events WHERE agent_id = ?1",
            params![agent_id],
            |r| r.get(0),
        )?;
        let total = usize::try_from(total_i64)
            .unwrap_or(events.len())
            .max(events.len());
        Ok((events, total))
    }
    /// Fetch timeline events strictly older than `before_seq` bounded by `limit` and `max_bytes`,
    /// returning `(ascending_events, has_more_older)`.
    pub fn fetch_timeline_before_budgeted(
        &self,
        agent_id: &str,
        before_seq: u64,
        limit: usize,
        max_bytes: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        if before_seq <= 1 {
            return Ok((Vec::new(), false));
        }
        let limit = limit.max(1);
        let before_i64 = i64::try_from(before_seq)
            .map_err(|_| StoreError::InvalidArgument("before_seq exceeds i64".into()))?;
        let conn = self.read_conn()?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM timeline_events
             WHERE agent_id = ?1 AND seq < ?2
             ORDER BY seq DESC
             LIMIT ?3",
        )?;
        let (mut events, has_more_older) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id, before_i64, fetch_limit],
            limit,
            max_bytes,
        )?;
        events.reverse();
        Ok((events, has_more_older))
    }
    /// Persist a pre-turn workspace tree snapshot keyed by `(agent_id, prompt_seq)`.
    pub fn save_turn_checkpoint(
        &self,
        agent_id: &str,
        prompt_seq: u64,
        turn_id: Option<&str>,
        tree_oid: &str,
    ) -> Result<(), StoreError> {
        let prompt_seq_i64 = i64::try_from(prompt_seq)
            .map_err(|_| StoreError::InvalidArgument("prompt_seq exceeds i64".into()))?;
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO turn_checkpoints (agent_id, prompt_seq, turn_id, tree_oid, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(agent_id, prompt_seq) DO UPDATE SET
                turn_id = excluded.turn_id,
                tree_oid = excluded.tree_oid,
                created_at = excluded.created_at",
            params![
                agent_id,
                prompt_seq_i64,
                turn_id,
                tree_oid,
                Utc::now().to_rfc3339()
            ],
        )?;
        Ok(())
    }
    pub fn get_turn_checkpoint(
        &self,
        agent_id: &str,
        prompt_seq: u64,
    ) -> Result<Option<String>, StoreError> {
        let prompt_seq_i64 = i64::try_from(prompt_seq)
            .map_err(|_| StoreError::InvalidArgument("prompt_seq exceeds i64".into()))?;
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT tree_oid FROM turn_checkpoints WHERE agent_id = ?1 AND prompt_seq = ?2",
            params![agent_id, prompt_seq_i64],
            |r| r.get(0),
        )
        .optional()
        .map_err(Into::into)
    }
    /// Fetch all daemon timeline events at or after `from_seq` (used before rewind to inspect edits).
    pub fn fetch_timeline_from(
        &self,
        agent_id: &str,
        from_seq: u64,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let from_seq_i64 = i64::try_from(from_seq)
            .map_err(|_| StoreError::InvalidArgument("from_seq exceeds i64".into()))?;
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM timeline_events
             WHERE agent_id = ?1 AND seq >= ?2
             ORDER BY seq ASC",
        )?;
        let rows = stmt.query_map(params![agent_id, from_seq_i64], |row| {
            let seq = row.get::<_, i64>(0)? as u64;
            let epoch = row.get::<_, u32>(1)?;
            let ag_id: String = row.get(2)?;
            let turn_id: Option<String> = row.get(3)?;
            let ts_str: String = row.get(4)?;
            let payload_str: String = row.get(5)?;
            Ok((seq, epoch, ag_id, turn_id, ts_str, payload_str))
        })?;
        let mut events = Vec::new();
        for row in rows {
            let (seq, epoch, ag_id, turn_id, ts_str, payload_str) = row?;
            let payload: TimelinePayload = serde_json::from_str(&payload_str)?;
            events.push(TimelineEvent {
                seq,
                epoch,
                agent_id: ag_id,
                turn_id,
                timestamp: parse_ts(&ts_str),
                payload,
            });
        }
        Ok(events)
    }
    /// Atomically truncate `timeline_events` and `turn_checkpoints` from `to_before_seq` onward,
    /// increment `timeline_epoch`, clear `persistence_ref` so the next prompt starts cleanly from
    /// the rewound history, and return the updated `AgentSummary`, remaining events, and removed
    /// prompt text (if any).
    pub fn rewind_agent_timeline(
        &self,
        agent_id: &str,
        to_before_seq: u64,
    ) -> Result<Option<RewoundTimeline>, StoreError> {
        let to_before_i64 = i64::try_from(to_before_seq)
            .map_err(|_| StoreError::InvalidArgument("to_before_seq exceeds i64".into()))?;
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        let target_payload_str: Option<String> = tx
            .query_row(
                "SELECT payload_json FROM timeline_events WHERE agent_id = ?1 AND seq = ?2",
                params![agent_id, to_before_i64],
                |r| r.get(0),
            )
            .optional()?;

        let restored_prompt = target_payload_str.and_then(|s| {
            serde_json::from_str::<TimelinePayload>(&s)
                .ok()
                .and_then(|p| match p {
                    TimelinePayload::UserPrompt { text, .. } => Some(text),
                    _ => None,
                })
        });

        search::delete_daemon_fts_from_seq(&tx, agent_id, to_before_i64)?;
        tx.execute(
            "DELETE FROM timeline_events WHERE agent_id = ?1 AND seq >= ?2",
            params![agent_id, to_before_i64],
        )?;
        tx.execute(
            "DELETE FROM turn_checkpoints WHERE agent_id = ?1 AND prompt_seq >= ?2",
            params![agent_id, to_before_i64],
        )?;
        tx.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;

        let new_latest_seq: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM timeline_events WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let status_json = serde_json::to_string(&AgentStatus::Idle)?;
        let now = Utc::now();
        let now_str = now.to_rfc3339();
        sync_turn_lifecycle_for_status_in_tx(
            &tx,
            agent_id,
            &AgentStatus::Idle,
            now.timestamp_millis(),
            0,
            "",
        )?;
        tx.execute(
            "DELETE FROM provider_bg_tasks WHERE agent_id = ?1 AND ended_at_ms IS NULL",
            params![agent_id],
        )?;

        let updated_rows = tx.execute(
            "UPDATE agents
             SET latest_seq = ?1,
                 read_seq = MIN(read_seq, ?1),
                 attention_state = CASE WHEN ?1 = 0 THEN 'none' ELSE attention_state END,
                 timeline_epoch = timeline_epoch + 1,
                 persistence_ref = NULL,
                 status_json = ?2,
                 updated_at = ?3
             WHERE agent_id = ?4",
            params![new_latest_seq, status_json, now_str, agent_id],
        )?;
        if updated_rows == 0 {
            return Ok(None);
        }

        let select_sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
        let agent = tx
            .query_row(&select_sql, params![agent_id], map_agent_row)
            .optional()?;
        let Some(agent) = agent else {
            return Ok(None);
        };

        let mut remaining = Vec::new();
        let mut approx_bytes: usize = 0;
        let max_inline_bytes = orbit_protocol::MAX_WIRE_TIMELINE_PAGE_BYTES;
        {
            let mut stmt = tx.prepare(
                "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
                 FROM timeline_events
                 WHERE agent_id = ?1
                 ORDER BY seq ASC",
            )?;
            let rows = stmt.query_map(params![agent_id], |row| {
                let seq = row.get::<_, i64>(0)? as u64;
                let epoch = row.get::<_, u32>(1)?;
                let ag_id: String = row.get(2)?;
                let turn_id: Option<String> = row.get(3)?;
                let ts_str: String = row.get(4)?;
                let payload_str: String = row.get(5)?;
                Ok((seq, epoch, ag_id, turn_id, ts_str, payload_str))
            })?;
            for row in rows {
                let (seq, epoch, ag_id, turn_id, ts_str, payload_str) = row?;
                let row_bytes = payload_str.len().saturating_add(128);
                if !remaining.is_empty()
                    && approx_bytes.saturating_add(row_bytes) > max_inline_bytes
                {
                    break;
                }
                let payload: TimelinePayload = serde_json::from_str(&payload_str)?;
                approx_bytes = approx_bytes.saturating_add(row_bytes);
                remaining.push(TimelineEvent {
                    seq,
                    epoch,
                    agent_id: ag_id,
                    turn_id,
                    timestamp: parse_ts(&ts_str),
                    payload,
                });
            }
        }

        tx.commit()?;
        Ok(Some(RewoundTimeline {
            agent,
            events: remaining,
            restored_prompt,
        }))
    }
    /// Result returned by [`OrbitStore::clone_timeline_events_up_to`].
    ///
    /// Computed atomically inside the same `IMMEDIATE` transaction as the copy so callers
    /// never suffer a TOCTOU race deciding whether the full tail was cloned.
    pub fn clone_timeline_events_up_to(
        &self,
        source_agent_id: &str,
        target_agent_id: &str,
        up_to_seq: Option<u64>,
    ) -> Result<ClonedTimelineOutcome, StoreError> {
        if source_agent_id == target_agent_id {
            return Err(StoreError::InvalidArgument(
                "source_agent_id and target_agent_id must be distinct".into(),
            ));
        }
        let upper_i64 = up_to_seq
            .map(i64::try_from)
            .transpose()
            .map_err(|_| StoreError::InvalidArgument("up_to_seq exceeds i64".into()))?;

        struct RawClonedRow {
            seq: u64,
            epoch: u32,
            turn_id: Option<String>,
            timestamp: String,
            payload: TimelinePayload,
        }

        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;

        let source_max_seq_i64: i64 = tx.query_row(
            "SELECT COALESCE(MAX(seq), 0) FROM timeline_events WHERE agent_id = ?1",
            params![source_agent_id],
            |r| r.get(0),
        )?;
        let source_max_seq = u64::try_from(source_max_seq_i64).unwrap_or(0);
        let cloned_full_tail = up_to_seq.is_none_or(|u| u >= source_max_seq);

        let raw_rows: Vec<RawClonedRow> = {
            let mut stmt = tx.prepare(
                "SELECT seq, epoch, turn_id, timestamp, payload_json
                 FROM timeline_events
                 WHERE agent_id = ?1 AND (?2 IS NULL OR seq <= ?2)
                 ORDER BY seq ASC",
            )?;
            let mapped = stmt.query_map(params![source_agent_id, upper_i64], |row| {
                let seq_i64: i64 = row.get(0)?;
                let epoch: u32 = row.get(1)?;
                let turn_id: Option<String> = row.get(2)?;
                let timestamp: String = row.get(3)?;
                let payload_json: String = row.get(4)?;
                Ok((seq_i64, epoch, turn_id, timestamp, payload_json))
            })?;
            let mut out = Vec::new();
            for item in mapped {
                let (seq_i64, epoch, turn_id, timestamp, payload_json) = item?;
                let payload: TimelinePayload = serde_json::from_str(&payload_json)?;
                out.push(RawClonedRow {
                    seq: u64::try_from(seq_i64).unwrap_or(0),
                    epoch,
                    turn_id,
                    timestamp,
                    payload,
                });
            }
            out
        };

        let effective_source_seq = raw_rows.last().map(|r| r.seq).filter(|&s| s > 0);

        // Scan the selected prefix to normalize unfinished in-flight states cleanly:
        // - Unresolved PermissionRequest / QuestionRequest rows are stripped.
        // - ToolCall rows still Running at the end of the prefix are settled as Failed with
        //   `background_task: None` so forked agents never hijack parent background tasks.
        // - Streaming AssistantMessage rows are finalized (`streaming: false`) so they render
        //   cleanly and are indexed in FTS5.
        // - Trailing transient StatusChanged rows (Running/Initializing/AwaitingPermission/
        //   AutonomousWakeup) are dropped.
        let mut resolved_perm_ids = std::collections::HashSet::<String>::new();
        let mut resolved_question_ids = std::collections::HashSet::<String>::new();
        let mut final_tool_status = std::collections::HashMap::<String, ToolCallStatus>::new();
        for r in &raw_rows {
            match &r.payload {
                TimelinePayload::PermissionResolved { request_id, .. } => {
                    resolved_perm_ids.insert(request_id.clone());
                }
                TimelinePayload::QuestionResolved { request_id, .. } => {
                    resolved_question_ids.insert(request_id.clone());
                }
                TimelinePayload::ToolCall {
                    call_id, status, ..
                } => {
                    final_tool_status.insert(call_id.clone(), *status);
                }
                _ => {}
            }
        }

        let mut normalized: Vec<RawClonedRow> = Vec::with_capacity(raw_rows.len());
        for mut r in raw_rows {
            match &mut r.payload {
                TimelinePayload::PermissionRequest { request_id, .. }
                    if !resolved_perm_ids.contains(request_id) =>
                {
                    continue;
                }
                TimelinePayload::QuestionRequest { request_id, .. }
                    if !resolved_question_ids.contains(request_id) =>
                {
                    continue;
                }
                TimelinePayload::ToolCall {
                    call_id,
                    status,
                    background_task,
                    ..
                } => {
                    if *status == ToolCallStatus::Running
                        && final_tool_status.get(call_id) == Some(&ToolCallStatus::Running)
                    {
                        *status = ToolCallStatus::Failed;
                        *background_task = None;
                    }
                }
                TimelinePayload::AssistantMessage { streaming, .. } if *streaming => {
                    *streaming = false;
                }
                _ => {}
            }
            normalized.push(r);
        }

        while let Some(last) = normalized.last() {
            let is_transient_status = matches!(
                &last.payload,
                TimelinePayload::StatusChanged {
                    status: AgentStatus::Running { .. }
                        | AgentStatus::Initializing
                        | AgentStatus::AwaitingPermission { .. }
                        | AgentStatus::AutonomousWakeup { .. }
                        | AgentStatus::Waiting { .. }
                }
            );
            if is_transient_status {
                normalized.pop();
            } else {
                break;
            }
        }

        let mut new_latest_seq_i64: i64 = 0;
        let mut copied_count: usize = 0;

        for row in normalized {
            let payload_json = serde_json::to_string(&row.payload)?;
            let eff_type = payload_event_type(&row.payload);
            let eff_ckey = crate::coalesce_key(&row.payload);

            {
                let mut ins_stmt = tx.prepare_cached(
                    "INSERT INTO timeline_events (
                        epoch, agent_id, turn_id, timestamp, payload_json, event_type, coalesce_key
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                )?;
                ins_stmt.execute(params![
                    row.epoch,
                    target_agent_id,
                    row.turn_id,
                    row.timestamp,
                    payload_json,
                    eff_type,
                    eff_ckey.as_deref(),
                ])?;
            }
            let new_seq_i64 = tx.last_insert_rowid();
            search::sync_daemon_fts_insert(&tx, new_seq_i64, target_agent_id, &row.payload)?;
            new_latest_seq_i64 = new_seq_i64;
            copied_count += 1;
        }

        let effective_source_seq_i64 = effective_source_seq
            .map(i64::try_from)
            .transpose()
            .map_err(|_| StoreError::InvalidArgument("effective_source_seq exceeds i64".into()))?;
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "UPDATE agents
             SET latest_seq = MAX(latest_seq, ?1),
                 read_seq = MAX(read_seq, ?1),
                 forked_at_seq = ?2,
                 updated_at = ?3
             WHERE agent_id = ?4",
            params![
                new_latest_seq_i64,
                effective_source_seq_i64,
                now_str,
                target_agent_id
            ],
        )?;

        tx.commit()?;
        Ok(ClonedTimelineOutcome {
            new_latest_seq: u64::try_from(new_latest_seq_i64).unwrap_or(0),
            copied_count,
            cloned_full_tail,
            effective_source_seq,
        })
    }
}

/// Query the maximum boundary sequence before which coalescing MUST stop, using independent
/// indexed `ORDER BY seq DESC LIMIT 1` scalar subqueries so SQLite performs O(log N) seeks on
/// `idx_timeline_agent_type_seq` (daemon) or `idx_replica_host_agent_type_seq` (replica) instead
/// of scanning every event for the agent.
///
/// Pass `replica_host_id = None` for daemon `timeline_events`, or `Some(host_id)` for
/// `client_replica_events` scoped strictly to `(host_id, agent_id)`.
pub(crate) fn query_coalesce_boundary_seq(
    tx: &rusqlite::Transaction<'_>,
    replica_host_id: Option<&str>,
    agent_id: &str,
    payload: &TimelinePayload,
    upper_seq: Option<u64>,
) -> Result<i64, StoreError> {
    let stop_at_tool = matches!(
        payload,
        TimelinePayload::AssistantMessage { .. } | TimelinePayload::AssistantThinking { .. }
    );
    let upper_i64 = match upper_seq {
        Some(s) => Some(
            i64::try_from(s)
                .map_err(|_| StoreError::InvalidArgument("upper_seq exceeds i64".into()))?,
        ),
        None => None,
    };
    match (replica_host_id, stop_at_tool, upper_i64) {
        (None, true, Some(max_s)) => {
            let mut stmt = tx.prepare_cached(
                "SELECT MAX(
                     COALESCE((SELECT seq FROM timeline_events WHERE agent_id = ?1 AND event_type = 'user_prompt' AND seq < ?2 ORDER BY seq DESC LIMIT 1), 0),
                     COALESCE((SELECT seq FROM timeline_events WHERE agent_id = ?1 AND event_type = 'agent_message' AND seq < ?2 ORDER BY seq DESC LIMIT 1), 0),
                     COALESCE((SELECT seq FROM timeline_events WHERE agent_id = ?1 AND event_type = 'tool_call' AND seq < ?2 ORDER BY seq DESC LIMIT 1), 0)
                 )",
            )?;
            Ok(stmt.query_row(params![agent_id, max_s], |r| r.get(0))?)
        }
        (None, true, None) => {
            let mut stmt = tx.prepare_cached(
                "SELECT MAX(
                     COALESCE((SELECT seq FROM timeline_events WHERE agent_id = ?1 AND event_type = 'user_prompt' ORDER BY seq DESC LIMIT 1), 0),
                     COALESCE((SELECT seq FROM timeline_events WHERE agent_id = ?1 AND event_type = 'agent_message' ORDER BY seq DESC LIMIT 1), 0),
                     COALESCE((SELECT seq FROM timeline_events WHERE agent_id = ?1 AND event_type = 'tool_call' ORDER BY seq DESC LIMIT 1), 0)
                 )",
            )?;
            Ok(stmt.query_row(params![agent_id], |r| r.get(0))?)
        }
        (None, false, Some(max_s)) => {
            let mut stmt = tx.prepare_cached(
                "SELECT MAX(
                     COALESCE((
                         SELECT seq FROM timeline_events
                         WHERE agent_id = ?1 AND event_type = 'user_prompt' AND seq < ?2
                         ORDER BY seq DESC LIMIT 1
                     ), 0),
                     COALESCE((
                         SELECT seq FROM timeline_events
                         WHERE agent_id = ?1 AND event_type = 'agent_message' AND seq < ?2
                           AND COALESCE(json_extract(payload_json, '$.delivery_status'), '') != 'queued'
                           AND json_extract(payload_json, '$.blocking_turn_id') IS NULL
                         ORDER BY seq DESC LIMIT 1
                     ), 0)
                 )",
            )?;
            Ok(stmt.query_row(params![agent_id, max_s], |r| r.get(0))?)
        }
        (None, false, None) => {
            let mut stmt = tx.prepare_cached(
                "SELECT MAX(
                     COALESCE((
                         SELECT seq FROM timeline_events
                         WHERE agent_id = ?1 AND event_type = 'user_prompt'
                         ORDER BY seq DESC LIMIT 1
                     ), 0),
                     COALESCE((
                         SELECT seq FROM timeline_events
                         WHERE agent_id = ?1 AND event_type = 'agent_message'
                           AND COALESCE(json_extract(payload_json, '$.delivery_status'), '') != 'queued'
                           AND json_extract(payload_json, '$.blocking_turn_id') IS NULL
                         ORDER BY seq DESC LIMIT 1
                     ), 0)
                 )",
            )?;
            Ok(stmt.query_row(params![agent_id], |r| r.get(0))?)
        }
        (Some(host_id), true, Some(max_s)) => {
            let mut stmt = tx.prepare_cached(
                "SELECT MAX(
                     COALESCE((SELECT seq FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'user_prompt' AND seq < ?3 ORDER BY seq DESC LIMIT 1), 0),
                     COALESCE((SELECT seq FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'agent_message' AND seq < ?3 ORDER BY seq DESC LIMIT 1), 0),
                     COALESCE((SELECT seq FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'tool_call' AND seq < ?3 ORDER BY seq DESC LIMIT 1), 0)
                 )",
            )?;
            Ok(stmt.query_row(params![host_id, agent_id, max_s], |r| r.get(0))?)
        }
        (Some(host_id), true, None) => {
            let mut stmt = tx.prepare_cached(
                "SELECT MAX(
                     COALESCE((SELECT seq FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'user_prompt' ORDER BY seq DESC LIMIT 1), 0),
                     COALESCE((SELECT seq FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'agent_message' ORDER BY seq DESC LIMIT 1), 0),
                     COALESCE((SELECT seq FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'tool_call' ORDER BY seq DESC LIMIT 1), 0)
                 )",
            )?;
            Ok(stmt.query_row(params![host_id, agent_id], |r| r.get(0))?)
        }
        (Some(host_id), false, Some(max_s)) => {
            let mut stmt = tx.prepare_cached(
                "SELECT MAX(
                     COALESCE((
                         SELECT seq FROM client_replica_events
                         WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'user_prompt' AND seq < ?3
                         ORDER BY seq DESC LIMIT 1
                     ), 0),
                     COALESCE((
                         SELECT seq FROM client_replica_events
                         WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'agent_message' AND seq < ?3
                           AND COALESCE(json_extract(payload_json, '$.delivery_status'), '') != 'queued'
                           AND json_extract(payload_json, '$.blocking_turn_id') IS NULL
                         ORDER BY seq DESC LIMIT 1
                     ), 0)
                 )",
            )?;
            Ok(stmt.query_row(params![host_id, agent_id, max_s], |r| r.get(0))?)
        }
        (Some(host_id), false, None) => {
            let mut stmt = tx.prepare_cached(
                "SELECT MAX(
                     COALESCE((
                         SELECT seq FROM client_replica_events
                         WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'user_prompt'
                         ORDER BY seq DESC LIMIT 1
                     ), 0),
                     COALESCE((
                         SELECT seq FROM client_replica_events
                         WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'agent_message'
                           AND COALESCE(json_extract(payload_json, '$.delivery_status'), '') != 'queued'
                           AND json_extract(payload_json, '$.blocking_turn_id') IS NULL
                         ORDER BY seq DESC LIMIT 1
                     ), 0)
                 )",
            )?;
            Ok(stmt.query_row(params![host_id, agent_id], |r| r.get(0))?)
        }
    }
}

pub(crate) fn patch_agent_message_delivery_in_table(
    tx: &rusqlite::Transaction<'_>,
    replica_host_id: Option<&str>,
    agent_id: &str,
    delivery_payload: &TimelinePayload,
) -> Result<(), StoreError> {
    let TimelinePayload::AgentMessageDeliveryUpdated {
        message_id,
        status,
        delivery_turn_id,
        blocking_turn_id,
        timestamp_ms,
    } = delivery_payload
    else {
        return Ok(());
    };
    if message_id.trim().is_empty() {
        return Ok(());
    }
    let existing: Option<(i64, String)> = match replica_host_id {
        None => tx
            .prepare_cached(
                "SELECT seq, payload_json
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND event_type = 'agent_message'
                   AND json_extract(payload_json, '$.message_id') = ?2
                 ORDER BY seq DESC
                 LIMIT 1",
            )?
            .query_row(params![agent_id, message_id], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .optional()?,
        Some(host_id) => tx
            .prepare_cached(
                "SELECT seq, payload_json
                 FROM client_replica_events
                 WHERE host_id = ?1
                   AND agent_id = ?2
                   AND event_type = 'agent_message'
                   AND json_extract(payload_json, '$.message_id') = ?3
                 ORDER BY seq DESC
                 LIMIT 1",
            )?
            .query_row(params![host_id, agent_id, message_id], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .optional()?,
    };
    let Some((target_seq, raw_json)) = existing else {
        return Ok(());
    };
    let Ok(mut target_payload) = serde_json::from_str::<TimelinePayload>(&raw_json) else {
        return Ok(());
    };
    if let TimelinePayload::AgentMessage {
        ref mut delivery_status,
        delivery_turn_id: ref mut d_turn,
        blocking_turn_id: ref mut b_turn,
        ref mut dispatched_at_ms,
        ref mut settled_at_ms,
        ..
    } = target_payload
    {
        *delivery_status = Some(*status);
        if let Some(tid) = delivery_turn_id {
            *d_turn = Some(tid.clone());
        }
        match status {
            orbit_protocol::AgentMessageDeliveryStatus::Queued => {
                if let Some(btid) = blocking_turn_id {
                    *b_turn = Some(btid.clone());
                }
            }
            orbit_protocol::AgentMessageDeliveryStatus::Dispatched => {
                *b_turn = None;
                if dispatched_at_ms.is_none() {
                    *dispatched_at_ms = Some(*timestamp_ms);
                }
            }
            orbit_protocol::AgentMessageDeliveryStatus::Settled => {
                *b_turn = None;
                if dispatched_at_ms.is_none() {
                    *dispatched_at_ms = Some(*timestamp_ms);
                }
                *settled_at_ms = Some(*timestamp_ms);
            }
            orbit_protocol::AgentMessageDeliveryStatus::Dropped => {
                *b_turn = None;
                *settled_at_ms = Some(*timestamp_ms);
            }
        }
        let updated_json = serde_json::to_string(&target_payload)?;
        match replica_host_id {
            None => {
                tx.prepare_cached(
                    "UPDATE timeline_events SET payload_json = ?1 WHERE agent_id = ?2 AND seq = ?3",
                )?
                .execute(params![updated_json, agent_id, target_seq])?;
            }
            Some(host_id) => {
                tx.prepare_cached(
                    "UPDATE client_replica_events SET payload_json = ?1 WHERE host_id = ?2 AND agent_id = ?3 AND seq = ?4",
                )?
                .execute(params![updated_json, host_id, agent_id, target_seq])?;
            }
        }
    }
    Ok(())
}

pub(crate) fn payload_event_type(payload: &TimelinePayload) -> &'static str {
    match payload {
        TimelinePayload::UserPrompt { .. } => "user_prompt",
        TimelinePayload::AssistantThinking { .. } => "assistant_thinking",
        TimelinePayload::AssistantMessage { .. } => "assistant_message",
        TimelinePayload::ToolCall { .. } => "tool_call",
        TimelinePayload::PermissionRequest { .. } => "permission_request",
        TimelinePayload::PermissionResolved { .. } => "permission_resolved",
        TimelinePayload::QuestionRequest { .. } => "question_request",
        TimelinePayload::QuestionResolved { .. } => "question_resolved",
        TimelinePayload::Notice { .. } => "notice",
        TimelinePayload::AgentMessage { .. } => "agent_message",
        TimelinePayload::AgentMessageDeliveryUpdated { .. } => "agent_message_delivery_updated",
        TimelinePayload::StatusChanged { .. } => "status_changed",
    }
}

fn is_legacy_shared_item_id(raw_id: &str) -> bool {
    matches!(
        raw_id,
        "agy_msg_default" | "agy_thought_default" | "codex_msg" | "codex_rsn" | "item"
    )
}

pub(crate) fn coalesce_key(payload: &TimelinePayload) -> Option<String> {
    coalesce_identity(payload).map(|(k, v)| format!("{k}:{v}"))
}

fn coalesce_identity(payload: &TimelinePayload) -> Option<(&'static str, &str)> {
    match payload {
        TimelinePayload::AssistantMessage { item_id, .. }
        | TimelinePayload::AssistantThinking { item_id, .. }
            if !item_id.is_empty() =>
        {
            Some(("item_id", item_id.as_str()))
        }
        TimelinePayload::ToolCall { call_id, .. } if !call_id.is_empty() => {
            Some(("call_id", call_id.as_str()))
        }
        _ => None,
    }
}

pub(crate) type StoredUserPromptMatch = (Option<String>, String, Vec<PromptBadge>, DateTime<Utc>);

pub(crate) fn find_user_prompt_by_message_id_conn(
    conn: &Connection,
    agent_id: &str,
    message_id: &str,
) -> Result<Option<StoredUserPromptMatch>, StoreError> {
    if message_id.trim().is_empty() {
        return Ok(None);
    }
    let mut stmt = conn.prepare(
        "SELECT turn_id, timestamp, payload_json
         FROM timeline_events
         WHERE agent_id = ?1
           AND event_type = 'user_prompt'",
    )?;
    let mut rows = stmt.query(params![agent_id])?;
    while let Some(row) = rows.next()? {
        let turn_id: Option<String> = row.get(0)?;
        let ts_str: String = row.get(1)?;
        let payload_str: String = row.get(2)?;
        if let Ok(TimelinePayload::UserPrompt {
            message_id: existing_id,
            text,
            badges,
        }) = serde_json::from_str::<TimelinePayload>(&payload_str)
            && existing_id == message_id
        {
            return Ok(Some((turn_id, text, badges, parse_ts(&ts_str))));
        }
    }
    Ok(None)
}
