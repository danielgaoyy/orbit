//! Durable turn replay checkpoints and fallback tail records.

use rusqlite::{OptionalExtension, params};

use crate::{OrbitStore, StoreError};

pub const REPLAY_CHECKPOINT_STATE_REPLAYING: &str = "replaying";
pub const REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP: &str = "completed_pending_cleanup";

/// Durable per-`(agent_id, message_id)` spill-replay checkpoint persisted atomically inside the
/// same SQLite transaction as each replayed event, plus the C3a `'completed_pending_cleanup'`
/// tombstone preventing duplicate replay if the process crashes between C3a commit and C3b disk
/// file removal (R10-02 / R10-03 / R11-03 / R12-03).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredTurnReplayCheckpoint {
    pub agent_id: String,
    pub message_id: String,
    pub turn_id: String,
    pub committed_spill_count: u64,
    pub committed_byte_offset: u64,
    pub required_spill_count: u64,
    pub state: String,
}

impl StoredTurnReplayCheckpoint {
    pub fn is_completed_pending_cleanup(&self) -> bool {
        self.state == REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP
    }
}

/// Durable SQLite fallback record for buffered turn events that could not yet be appended to disk
/// JSONL (e.g. spill file/directory unwritable across first flush and restart) (R12-03 / R17-05).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredTurnReplayTailRecord {
    pub spill_index: u64,
    pub seq: u64,
    pub expected_gen: u64,
    pub payload_json: String,
    /// Source shim output frame sequence that produced this event (`0` if unknown / non-shim), so
    /// cold reattach never preloads into provider accumulators frames that the surviving shim will
    /// replay again (R17-05).
    pub source_shim_seq: u64,
    /// Source shim generation token corresponding to `source_shim_seq` (R17-05).
    pub source_shim_gen: String,
}

impl OrbitStore {
    pub(crate) fn replay_checkpoint_already_committed_in_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        message_id: &str,
        spill_index: u64,
    ) -> Result<bool, StoreError> {
        let existing: Option<(i64, String)> = tx
            .query_row(
                "SELECT committed_spill_count, state
                 FROM pending_turn_replay_checkpoints
                 WHERE agent_id = ?1 AND message_id = ?2",
                params![agent_id, message_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        Ok(existing.is_some_and(|(count, state)| {
            state == REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP
                || (count >= 0 && (count as u64) >= spill_index)
        }))
    }
    pub(crate) fn upsert_replay_checkpoint_in_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        replay_cp: Option<(&str, &str, u64, u64)>,
    ) -> Result<(), StoreError> {
        if let Some((msg_id, cp_tid, spill_index, next_byte_offset)) = replay_cp {
            tx.execute(
                "INSERT INTO pending_turn_replay_checkpoints
                    (agent_id, message_id, turn_id, committed_spill_count, committed_byte_offset, state)
                 VALUES (?1, ?2, ?3, ?4, ?5, 'replaying')
                 ON CONFLICT(agent_id, message_id) DO UPDATE SET
                    committed_spill_count = MAX(committed_spill_count, excluded.committed_spill_count),
                    committed_byte_offset = MAX(committed_byte_offset, excluded.committed_byte_offset)",
                params![
                    agent_id,
                    msg_id,
                    cp_tid,
                    spill_index as i64,
                    next_byte_offset as i64
                ],
            )?;
        }
        Ok(())
    }
    /// Lists all still-active (`state != 'completed_pending_cleanup'`) turn replay checkpoints
    /// for `agent_id` in oldest-first order for three-source open streaming hydration (R16-04).
    pub fn list_active_turn_replay_checkpoints(
        &self,
        agent_id: &str,
    ) -> Result<Vec<StoredTurnReplayCheckpoint>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT agent_id, message_id, turn_id, committed_spill_count, committed_byte_offset,
                    state, required_spill_count
             FROM pending_turn_replay_checkpoints
             WHERE agent_id = ?1 AND state != ?2
             ORDER BY rowid ASC",
        )?;
        let rows = stmt.query_map(
            params![agent_id, REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP],
            |r| {
                Ok(StoredTurnReplayCheckpoint {
                    agent_id: r.get(0)?,
                    message_id: r.get(1)?,
                    turn_id: r.get(2)?,
                    committed_spill_count: r.get::<_, i64>(3)?.max(0) as u64,
                    committed_byte_offset: r.get::<_, i64>(4)?.max(0) as u64,
                    state: r.get(5)?,
                    required_spill_count: r.get::<_, i64>(6)?.max(0) as u64,
                })
            },
        )?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
    /// Reads the durable turn-spill replay checkpoint for `(agent_id, message_id)` (R10-03 / R11-03 / R12-03).
    pub fn get_turn_replay_checkpoint(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<Option<StoredTurnReplayCheckpoint>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT agent_id, message_id, turn_id, committed_spill_count, committed_byte_offset, required_spill_count, state
             FROM pending_turn_replay_checkpoints
             WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
            |r| {
                Ok(StoredTurnReplayCheckpoint {
                    agent_id: r.get(0)?,
                    message_id: r.get(1)?,
                    turn_id: r.get(2)?,
                    committed_spill_count: r.get::<_, i64>(3)?.max(0) as u64,
                    committed_byte_offset: r.get::<_, i64>(4)?.max(0) as u64,
                    required_spill_count: r.get::<_, i64>(5)?.max(0) as u64,
                    state: r.get(6)?,
                })
            },
        )
        .optional()
        .map_err(StoreError::from)
    }
    /// Atomically persists unflushed turn tail records and raises `required_spill_count` in
    /// SQLite when the disk spill JSONL/manifest path is unwritable (R12-03 / R13-04).
    ///
    /// Inside the SAME SQLite transaction, verifies that:
    /// 1. `pending_prompt_dispatches` STILL holds an active dispatch intent for
    ///    `(agent_id, message_id)` matching `turn_id` (if Phase C3a already finalized & deleted
    ///    the dispatch row, or the intent was cancelled, a late async fallback task returns
    ///    `Ok(false)` and NEVER recreates an orphaned checkpoint or tail row!);
    /// 2. `pending_turn_replay_checkpoints.state` is not `'completed_pending_cleanup'`.
    pub fn persist_turn_replay_tail_fallback(
        &self,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
        required_spill_count: u64,
        records: &[StoredTurnReplayTailRecord],
    ) -> Result<bool, StoreError> {
        if required_spill_count == 0 && records.is_empty() {
            return Ok(false);
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let active_dispatch_tid: Option<String> = tx
            .query_row(
                "SELECT turn_id FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND message_id = ?2",
                params![agent_id, message_id],
                |r| r.get(0),
            )
            .optional()?;
        if active_dispatch_tid.as_deref() != Some(turn_id) {
            return Ok(false);
        }
        let existing_state: Option<String> = tx
            .query_row(
                "SELECT state FROM pending_turn_replay_checkpoints
                 WHERE agent_id = ?1 AND message_id = ?2",
                params![agent_id, message_id],
                |r| r.get(0),
            )
            .optional()?;
        if existing_state.as_deref() == Some(REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP) {
            return Ok(false);
        }
        tx.execute(
            "INSERT INTO pending_turn_replay_checkpoints
                (agent_id, message_id, turn_id, committed_spill_count, committed_byte_offset, required_spill_count, state)
             VALUES (?1, ?2, ?3, 0, 0, ?4, 'replaying')
             ON CONFLICT(agent_id, message_id) DO UPDATE SET
                required_spill_count = MAX(required_spill_count, excluded.required_spill_count)",
            params![agent_id, message_id, turn_id, required_spill_count as i64],
        )?;
        for rec in records {
            tx.execute(
                "INSERT OR REPLACE INTO pending_turn_replay_tail
                    (agent_id, message_id, spill_index, seq, expected_gen, payload_json, source_shim_seq, source_shim_gen)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                params![
                    agent_id,
                    message_id,
                    rec.spill_index as i64,
                    rec.seq as i64,
                    rec.expected_gen as i64,
                    &rec.payload_json,
                    rec.source_shim_seq as i64,
                    &rec.source_shim_gen,
                ],
            )?;
        }
        tx.commit()?;
        Ok(true)
    }
    /// Loads durable SQLite fallback tail records strictly after `after_spill_index` in ascending
    /// `spill_index` order (R12-03 / R17-05).
    pub fn load_turn_replay_tail_after(
        &self,
        agent_id: &str,
        message_id: &str,
        after_spill_index: u64,
    ) -> Result<Vec<StoredTurnReplayTailRecord>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT spill_index, seq, expected_gen, payload_json, source_shim_seq, source_shim_gen
             FROM pending_turn_replay_tail
             WHERE agent_id = ?1 AND message_id = ?2 AND spill_index > ?3
             ORDER BY spill_index ASC",
        )?;
        let rows = stmt.query_map(
            params![agent_id, message_id, after_spill_index as i64],
            |r| {
                Ok(StoredTurnReplayTailRecord {
                    spill_index: r.get::<_, i64>(0)?.max(0) as u64,
                    seq: r.get::<_, i64>(1)?.max(0) as u64,
                    expected_gen: r.get::<_, i64>(2)?.max(0) as u64,
                    payload_json: r.get(3)?,
                    source_shim_seq: r.get::<_, i64>(4)?.max(0) as u64,
                    source_shim_gen: r.get(5)?,
                })
            },
        )?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
    /// Advances the durable turn-spill replay checkpoint monotonically for non-timeline-insert
    /// replayed events (e.g. subagent upsert, background reconciliation, skipped stale status)
    /// (R10-03).
    pub fn upsert_turn_replay_checkpoint(
        &self,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
        committed_spill_count: u64,
        committed_byte_offset: u64,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        Self::upsert_replay_checkpoint_in_tx(
            &tx,
            agent_id,
            Some((
                message_id,
                turn_id,
                committed_spill_count,
                committed_byte_offset,
            )),
        )?;
        tx.commit()?;
        Ok(())
    }
    /// Phase C3c (R11-03): deletes the `'completed_pending_cleanup'` tombstone row strictly AFTER
    /// Phase C3b has verified that both `.jsonl` and `.manifest.json` no longer exist on disk.
    pub fn delete_completed_turn_replay_checkpoint(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM pending_turn_replay_checkpoints
             WHERE agent_id = ?1 AND message_id = ?2 AND state = ?3",
            params![
                agent_id,
                message_id,
                REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP
            ],
        )?;
        Ok(())
    }
}
