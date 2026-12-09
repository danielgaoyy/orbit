//! Shim cursors, frame gaps, replay checkpoints/tail, turn lifecycle, and streaming segment recovery.

use std::collections::HashMap;

use chrono::Utc;
use orbit_protocol::{AgentStatus, AgentSummary, TimelineEvent, TimelinePayload, ToolCallStatus};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};

use crate::{
    AGENT_SELECT_COLS, OrbitStore, StoreError, coalesce_key, load_foreground_started_at_ms_conn,
    load_queued_prompts_for_agent, map_agent_row, parse_ts, payload_event_type, search,
};

/// Snapshot of a confirmed open (`streaming == true`) assistant/thinking segment captured at the
/// last continuous confirmed shim cursor (`reconcile_after_shim_seq`) BEFORE any unconfirmed
/// post-gap ring frames mutate the row (`R31-02`). Ensures cross-gap rebuilds of the SAME open
/// segment preserve its exact original `item_id`, `timeline_seq`, `segment_index`, and confirmed
/// prefix bytes while replacing only the damaged suffix.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfirmedOpenSegmentSnapshot {
    pub item_id: String,
    pub timeline_seq: u64,
    pub segment_index: u64,
    pub item_kind: String,
    pub confirmed_text: String,
    pub confirmed_shim_seq: u64,
    pub first_source_shim_seq: u64,
}

/// Explicit sentinel stored in `unrecovered_turn_frame_gaps.confirmed_open_segment_json` when a
/// snapshot-aware build confirmed ZERO open assistant segments at `reconcile_after_shim_seq`
/// (`R32-01`), distinguishing it from `NULL` / `""` rows migrated from pre-R31 schemas.
pub const GAP_OPEN_SEGMENT_NONE_SENTINEL: &str = "none";

/// Explicit three-state open-segment snapshot persisted on `unrecovered_turn_frame_gaps`
/// (`R31-02` / `R32-01`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GapOpenSegmentSnapshotState {
    /// Confirmed open assistant segment existed at gap detection and its exact pre-gap prefix was
    /// captured before any degraded post-gap frames mutated the row.
    Captured(ConfirmedOpenSegmentSnapshot),
    /// Gap was recorded by a snapshot-aware build and confirmed ZERO open assistant segments at
    /// `reconcile_after_shim_seq`.
    ConfirmedNone,
    /// Gap row predates `confirmed_open_segment_json` (`NULL` / empty after schema upgrade) or has
    /// an unrecognized payload; rebuild MUST verify/recover any watermark-straddling open row via
    /// independent frame evidence or fail closed without deleting the existing open row.
    LegacyMissing,
}

impl GapOpenSegmentSnapshotState {
    pub fn from_option(opt: Option<ConfirmedOpenSegmentSnapshot>) -> Self {
        match opt {
            Some(snap) => Self::Captured(snap),
            None => Self::ConfirmedNone,
        }
    }

    pub fn captured(&self) -> Option<&ConfirmedOpenSegmentSnapshot> {
        match self {
            Self::Captured(snap) => Some(snap),
            Self::ConfirmedNone | Self::LegacyMissing => None,
        }
    }

    pub fn is_legacy_missing(&self) -> bool {
        matches!(self, Self::LegacyMissing)
    }

    pub fn to_db_column(&self) -> Option<String> {
        match self {
            Self::Captured(snap) => serde_json::to_string(snap).ok(),
            Self::ConfirmedNone => Some(GAP_OPEN_SEGMENT_NONE_SENTINEL.to_string()),
            Self::LegacyMissing => None,
        }
    }

    pub fn from_db_column(raw: Option<&str>) -> Self {
        let Some(trimmed) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
            return Self::LegacyMissing;
        };
        if trimmed == GAP_OPEN_SEGMENT_NONE_SENTINEL || trimmed == "{\"kind\":\"none\"}" {
            return Self::ConfirmedNone;
        }
        match serde_json::from_str::<ConfirmedOpenSegmentSnapshot>(trimmed) {
            Ok(snap) => Self::Captured(snap),
            Err(_) => Self::LegacyMissing,
        }
    }
}

/// Persisted unrecovered shim frame gap interval `[gap_start_seq, gap_end_seq]` for a turn
/// (`R28-02` / `R30-01` / `R30-02` / `R31-01` / `R31-02` / `R31-03` / `R32-01`). Survives
/// unlimited daemon restarts and subsequent turns, blocking premature `streaming = false`
/// finalization of the affected turn until valid frames covering the range — and matching any
/// persisted authoritative conflict digest — are recovered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredTurnFrameGap {
    pub agent_id: String,
    pub turn_id: String,
    pub shim_generation_id: String,
    pub shim_instance_id: String,
    pub gap_start_seq: u64,
    pub gap_end_seq: u64,
    pub reason: String,
    /// Authoritative live-ring frame SHA-256 captured from the same physical shim instance when
    /// a journal-vs-ring conflict was detected (`R30-01`). `None` for missing-frame gaps or
    /// journal-only conflicts.
    pub expected_frame_sha256: Option<String>,
    /// Comma-separated rejected/disputed frame SHA-256 digest(s) observed during a frame conflict
    /// (`R30-01` / `R31-03`), preventing an unmodified or disputed journal from resolving the
    /// conflict even after the authoritative frame naturally exits the live shim ring.
    pub rejected_frame_sha256: Option<String>,
    /// Continuous confirmed shim cursor watermark immediately preceding this gap (`R30-02`),
    /// bounding rebuild segment recovery and atomic row/FTS replacement strictly to
    /// `source_shim_seq > reconcile_after_shim_seq`.
    pub reconcile_after_shim_seq: u64,
    /// Explicit three-state open-segment snapshot (`Captured` / `ConfirmedNone` / `LegacyMissing`)
    /// at `reconcile_after_shim_seq` (`R31-02` / `R32-01`).
    pub confirmed_open_segment: GapOpenSegmentSnapshotState,
}

impl StoredTurnFrameGap {
    fn extract_hex64_after(haystack: &str, key: &str) -> Option<String> {
        let mut rest = haystack;
        while let Some(pos) = rest.find(key) {
            let after = &rest[pos + key.len()..];
            let hex: String = after
                .chars()
                .take_while(|c| c.is_ascii_hexdigit())
                .collect();
            if hex.len() == 64 {
                return Some(hex.to_ascii_lowercase());
            }
            rest = after;
        }
        None
    }

    /// Parses structured legacy conflict SHA-256 digests (`journal_sha256=...`, `live_sha256=...`)
    /// from pre-R30 `reason` strings during database migration and read fallback (`R31-01`).
    /// Returns `(expected_frame_sha256, rejected_frame_sha256)`.
    pub fn parse_legacy_conflict_digests_from_reason(
        reason: &str,
    ) -> (Option<String>, Option<String>) {
        let j_sha = Self::extract_hex64_after(reason, "journal_sha256=");
        let l_sha = Self::extract_hex64_after(reason, "live_sha256=");
        if j_sha.is_none() && l_sha.is_none() {
            return (None, None);
        }
        let lower = reason.to_ascii_lowercase();
        let live_is_authoritative = l_sha.is_some()
            && (lower.contains("live shim ring")
                || lower.contains("authoritative conflict digest")
                || (!lower.contains("duplicate frame")
                    && !lower.contains("across attribution journals")
                    && !lower.contains("in attribution journal")));
        if live_is_authoritative {
            let exp = l_sha;
            let rej = j_sha.filter(|j| exp.as_deref() != Some(j.as_str()));
            (exp, rej)
        } else {
            let mut disputed: Vec<String> = Vec::new();
            if let Some(j) = j_sha {
                disputed.push(j);
            }
            if let Some(l) = l_sha
                && !disputed.contains(&l)
            {
                disputed.push(l);
            }
            (None, (!disputed.is_empty()).then(|| disputed.join(",")))
        }
    }

    pub fn rejected_digests(&self) -> Vec<&str> {
        self.rejected_frame_sha256
            .as_deref()
            .map(|raw| {
                raw.split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default()
    }

    pub fn is_conflict_gap(&self) -> bool {
        self.expected_frame_sha256
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty())
            || !self.rejected_digests().is_empty()
            || self.reason.to_ascii_lowercase().contains("conflict")
    }

    /// Returns effective `(expected_frame_sha256, rejected_digests)`, applying legacy `reason`
    /// fallback (`R31-01`) and filtering out any stale rejected entry equal to the authoritative
    /// `expected_frame_sha256` (`R31-03`).
    pub fn effective_conflict_digests(&self) -> (Option<String>, Vec<String>) {
        let mut exp = self
            .expected_frame_sha256
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.to_ascii_lowercase());
        let mut rej: Vec<String> = self
            .rejected_digests()
            .into_iter()
            .map(|s| s.to_ascii_lowercase())
            .collect();
        if exp.is_none() && rej.is_empty() && self.is_conflict_gap() {
            let (parsed_exp, parsed_rej) =
                Self::parse_legacy_conflict_digests_from_reason(&self.reason);
            exp = parsed_exp;
            if let Some(r_csv) = parsed_rej {
                for part in r_csv.split(',').map(str::trim).filter(|s| !s.is_empty()) {
                    let lc = part.to_ascii_lowercase();
                    if !rej.contains(&lc) {
                        rej.push(lc);
                    }
                }
            }
        }
        if let Some(ref auth) = exp {
            rej.retain(|r| r != auth);
        }
        (exp, rej)
    }

    /// Evaluates whether a verified candidate frame digest (`candidate_sha256`, optionally confirmed
    /// directly against the surviving live shim ring of the same physical instance when
    /// `from_live_ring == true`) legally resolves this gap (`R30-01` / `R31-01` / `R31-03`).
    pub fn digest_satisfies(&self, candidate_sha256: &str, from_live_ring: bool) -> bool {
        let cand = candidate_sha256.trim().to_ascii_lowercase();
        if cand.is_empty() {
            return false;
        }
        let (exp_eff, rej_eff) = self.effective_conflict_digests();
        if let Some(ref expected) = exp_eff {
            // R31-03: Authoritative expected digest from the same physical shim instance NEVER
            // self-locks against a stale same-value entry in the disputed list.
            return cand == expected.as_str();
        }
        if !rej_eff.is_empty() {
            return from_live_ring || !rej_eff.iter().any(|r| r == &cand);
        }
        if self.is_conflict_gap() {
            // R31-01: Unparseable/anonymous legacy conflict row with ZERO recoverable digests MUST
            // fail closed for plain journal replays; only authoritative same-instance live-ring
            // evidence (`from_live_ring == true`) can clear it!
            return from_live_ring;
        }
        true
    }
}

/// Verified frame digest supplied to [`OrbitStore::commit_rebuilt_gap_turn_atomic`] so the SQLite
/// transaction itself re-enforces [`StoredTurnFrameGap::digest_satisfies`] before clearing any
/// conflict gap row (`R30-01`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedGapDigest {
    pub seq: u64,
    pub frame_sha256: String,
    pub from_live_ring: bool,
}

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

/// Open (`streaming == true`) assistant message segment recovered from main `timeline_events`
/// along with its persisted shim frame provenance `(source_shim_seq, source_shim_gen)` (R18-04).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredOpenStreamingSegment {
    pub timeline_seq: u64,
    pub item_id: String,
    pub text: String,
    pub source_shim_seq: u64,
    pub source_shim_gen: String,
    pub first_source_shim_seq: u64,
    /// `true` iff SQLite stored an explicit positive `first_source_shim_seq` (as opposed to `NULL`
    /// or `0` falling back to `source_shim_seq`), needed by `R32-01` to detect unsequenced legacy
    /// open rows fail-closed.
    pub has_explicit_first_source_shim_seq: bool,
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
    pub fn get_agent_shim_cursor(&self, agent_id: &str) -> Option<u64> {
        let key = format!("shim_cursor:{agent_id}");
        let conn = self.read_conn().ok()?;
        let raw: Option<String> = conn
            .query_row(
                "SELECT value_json FROM host_kv WHERE key = ?1",
                params![key],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten();
        raw.and_then(|s| serde_json::from_str::<u64>(&s).ok())
    }
    pub fn set_agent_shim_cursor(&self, agent_id: &str, seq: u64) -> Result<(), StoreError> {
        let key = format!("shim_cursor:{agent_id}");
        let val = serde_json::to_string(&seq)?;
        let now_ms = Utc::now().timestamp_millis();
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO host_kv (key, value_json, updated_at_ms)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = excluded.updated_at_ms",
            params![key, val, now_ms],
        )?;
        Ok(())
    }
    pub fn clear_agent_shim_cursor(&self, agent_id: &str) -> Result<(), StoreError> {
        let key = format!("shim_cursor:{agent_id}");
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute("DELETE FROM host_kv WHERE key = ?1", params![key])?;
        Ok(())
    }
    /// Reads both the persisted shim cursor and `shim_cursor_generation` for `agent_id` (R14-03).
    pub fn get_agent_shim_cursor_with_generation(&self, agent_id: &str) -> (Option<u64>, String) {
        let key = format!("shim_cursor:{agent_id}");
        let Ok(conn) = self.read_conn() else {
            return (None, String::new());
        };
        let gen_id: String = conn
            .query_row(
                "SELECT COALESCE(shim_cursor_generation, '') FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten()
            .unwrap_or_default();
        let seq = conn
            .query_row(
                "SELECT value_json FROM host_kv WHERE key = ?1",
                params![key],
                |r| r.get::<_, String>(0),
            )
            .optional()
            .ok()
            .flatten()
            .and_then(|s| serde_json::from_str::<u64>(&s).ok());
        (seq, gen_id)
    }
    /// Atomically binds `agent_id` to a brand-new shim generation and clears its shim cursor to 0
    /// inside ONE SQLite transaction so any late shutdown/flush snapshot from an older shim
    /// generation is strictly rejected (R14-03).
    pub fn reset_agent_shim_generation(
        &self,
        agent_id: &str,
        new_generation_id: &str,
    ) -> Result<(), StoreError> {
        self.reset_agent_shim_generation_with_instance(agent_id, new_generation_id, "")
    }
    /// Variant of [`Self::reset_agent_shim_generation`] that also records the physical
    /// `shim_instance_id` of the newly spawned shim process inside the same transaction (R27-03).
    pub fn reset_agent_shim_generation_with_instance(
        &self,
        agent_id: &str,
        new_generation_id: &str,
        new_instance_id: &str,
    ) -> Result<(), StoreError> {
        let key = format!("shim_cursor:{agent_id}");
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute(
            "UPDATE agents SET shim_cursor_generation = ?1, shim_instance_id = ?2 WHERE agent_id = ?3",
            params![new_generation_id, new_instance_id, agent_id],
        )?;
        tx.execute("DELETE FROM host_kv WHERE key = ?1", params![key])?;
        // R15-01: A brand-new shim generation starts with fresh driver queues; clear any stale
        // deferred prompts left behind by a previously exited shim so a future cold reattach on
        // the new shim never resurrects prompts from the dead generation.
        tx.execute(
            "DELETE FROM driver_deferred_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.commit()?;
        Ok(())
    }
    /// Reads the persisted physical `shim_instance_id` bound to `agent_id`, if any (R27-03).
    pub fn get_agent_shim_instance_id(&self, agent_id: &str) -> String {
        let Ok(conn) = self.read_conn() else {
            return String::new();
        };
        conn.query_row(
            "SELECT COALESCE(shim_instance_id, '') FROM agents WHERE agent_id = ?1",
            params![agent_id],
            |r| r.get::<_, String>(0),
        )
        .optional()
        .ok()
        .flatten()
        .unwrap_or_default()
    }
    /// Persists the verified physical `shim_instance_id` for `agent_id` when `shim_cursor_generation`
    /// matches `expected_generation_id` (R27-03).
    pub fn set_agent_shim_instance_id_for_generation(
        &self,
        agent_id: &str,
        expected_generation_id: &str,
        shim_instance_id: &str,
    ) -> Result<(), StoreError> {
        if shim_instance_id.trim().is_empty() {
            return Ok(());
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE agents SET shim_instance_id = ?1
             WHERE agent_id = ?2 AND COALESCE(shim_cursor_generation, '') = ?3",
            params![shim_instance_id, agent_id, expected_generation_id],
        )?;
        Ok(())
    }
    fn merge_rejected_digest_lists(existing: &str, incoming: &str) -> String {
        let mut out: Vec<String> = Vec::new();
        for part in existing.split(',').chain(incoming.split(',')) {
            let trimmed = part.trim().to_ascii_lowercase();
            if !trimmed.is_empty() && !out.contains(&trimmed) {
                out.push(trimmed);
            }
        }
        out.join(",")
    }
    /// Removes the authoritative `expected_frame_sha256` from the comma-separated disputed/rejected
    /// digest list (`R31-03`) so promoting an initially disputed frame to authoritative NEVER leaves
    /// the row mutually contradictory and self-locked.
    pub(crate) fn filter_out_authoritative_digest(
        rejected_csv: &str,
        authoritative_exp: &str,
    ) -> String {
        let auth = authoritative_exp.trim().to_ascii_lowercase();
        let mut out: Vec<String> = Vec::new();
        for part in rejected_csv.split(',') {
            let trimmed = part.trim().to_ascii_lowercase();
            if !trimmed.is_empty() && trimmed != auth && !out.contains(&trimmed) {
                out.push(trimmed);
            }
        }
        out.join(",")
    }
    fn enrich_existing_gap_metadata_in_conn(
        conn: &Connection,
        gap: &StoredTurnFrameGap,
    ) -> Result<(), StoreError> {
        let inc_exp = gap
            .expected_frame_sha256
            .as_deref()
            .map(str::trim)
            .unwrap_or("")
            .to_ascii_lowercase();
        let inc_rej = gap
            .rejected_frame_sha256
            .as_deref()
            .map(str::trim)
            .unwrap_or("");
        let inc_snap_state = &gap.confirmed_open_segment;
        let inc_snap_col = inc_snap_state.to_db_column();
        if inc_exp.is_empty()
            && inc_rej.is_empty()
            && gap.reconcile_after_shim_seq == 0
            && !matches!(inc_snap_state, GapOpenSegmentSnapshotState::Captured(_))
        {
            return Ok(());
        }
        let existing: Option<(String, String, i64, Option<String>)> = conn
            .query_row(
                "SELECT COALESCE(expected_frame_sha256, ''),
                        COALESCE(rejected_frame_sha256, ''),
                        COALESCE(reconcile_after_shim_seq, 0),
                        confirmed_open_segment_json
                 FROM unrecovered_turn_frame_gaps
                 WHERE agent_id = ?1
                   AND turn_id = ?2
                   AND gap_start_seq = ?3
                   AND gap_end_seq = ?4",
                params![
                    gap.agent_id,
                    gap.turn_id,
                    gap.gap_start_seq as i64,
                    gap.gap_end_seq as i64
                ],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let Some((cur_exp, cur_rej, cur_rec, cur_snap)) = existing else {
            return Ok(());
        };
        let new_exp = if cur_exp.trim().is_empty() && !inc_exp.is_empty() {
            inc_exp
        } else {
            cur_exp.trim().to_ascii_lowercase()
        };
        let merged_rej = Self::merge_rejected_digest_lists(&cur_rej, inc_rej);
        // R31-03: Whenever `new_exp` is non-empty (authoritative same-instance live ring verdict),
        // atomically remove `new_exp` from `rejected_frame_sha256` inside the SAME transaction!
        let new_rej = Self::filter_out_authoritative_digest(&merged_rej, &new_exp);
        let new_rec = if cur_rec == 0 && gap.reconcile_after_shim_seq > 0 {
            gap.reconcile_after_shim_seq as i64
        } else {
            cur_rec
        };
        // R31-02 / R32-01: NEVER overwrite an already-captured pre-gap confirmed open segment
        // snapshot, AND NEVER overwrite a `LegacyMissing` (`NULL`/`""`) row with `"none"` on a
        // later degraded reattach! Only upgrade `LegacyMissing` when incoming is a real `Captured`.
        let cur_snap_state = GapOpenSegmentSnapshotState::from_db_column(cur_snap.as_deref());
        let new_snap = if cur_snap_state.is_legacy_missing()
            && matches!(inc_snap_state, GapOpenSegmentSnapshotState::Captured(_))
        {
            inc_snap_col
        } else {
            cur_snap.clone()
        };
        if new_exp != cur_exp || new_rej != cur_rej || new_rec != cur_rec || new_snap != cur_snap {
            conn.execute(
                "UPDATE unrecovered_turn_frame_gaps
                 SET expected_frame_sha256 = ?1,
                     rejected_frame_sha256 = ?2,
                     reconcile_after_shim_seq = ?3,
                     confirmed_open_segment_json = ?4
                 WHERE agent_id = ?5
                   AND turn_id = ?6
                   AND gap_start_seq = ?7
                   AND gap_end_seq = ?8",
                params![
                    new_exp,
                    new_rej,
                    new_rec,
                    new_snap,
                    gap.agent_id,
                    gap.turn_id,
                    gap.gap_start_seq as i64,
                    gap.gap_end_seq as i64
                ],
            )?;
        }
        Ok(())
    }
    /// Persists an unrecovered missing/conflicting shim frame interval `[gap_start_seq, gap_end_seq]`
    /// for `(agent_id, turn_id)` so subsequent daemon restarts and later completed turns NEVER
    /// finalize this turn's truncated reply as `streaming = false` until covering valid frames arrive
    /// (R28-02 / R29-02 / R30-01 / R30-02 / R31-02 / R31-03 / R32-01). Uses `ON CONFLICT(...) DO NOTHING`
    /// rather than `INSERT OR IGNORE` so any SQLite trigger, disk, or schema error is propagated.
    pub fn record_unrecovered_turn_frame_gap(
        &self,
        gap: &StoredTurnFrameGap,
    ) -> Result<bool, StoreError> {
        if gap.turn_id.trim().is_empty() || gap.gap_start_seq > gap.gap_end_seq {
            return Ok(false);
        }
        let exp_str = gap
            .expected_frame_sha256
            .as_deref()
            .map(str::trim)
            .unwrap_or("")
            .to_ascii_lowercase();
        let rej_str = Self::filter_out_authoritative_digest(
            gap.rejected_frame_sha256
                .as_deref()
                .map(str::trim)
                .unwrap_or(""),
            &exp_str,
        );
        let snap_col = gap.confirmed_open_segment.to_db_column();
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let inserted = conn.execute(
            "INSERT INTO unrecovered_turn_frame_gaps
             (agent_id, turn_id, shim_generation_id, shim_instance_id, gap_start_seq, gap_end_seq,
              reason, expected_frame_sha256, rejected_frame_sha256, reconcile_after_shim_seq,
              confirmed_open_segment_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
             ON CONFLICT(agent_id, turn_id, gap_start_seq, gap_end_seq) DO NOTHING",
            params![
                gap.agent_id,
                gap.turn_id,
                gap.shim_generation_id,
                gap.shim_instance_id,
                gap.gap_start_seq as i64,
                gap.gap_end_seq as i64,
                gap.reason,
                exp_str,
                rej_str,
                gap.reconcile_after_shim_seq as i64,
                snap_col,
                Utc::now().to_rfc3339(),
            ],
        )?;
        if inserted == 0 {
            Self::enrich_existing_gap_metadata_in_conn(&conn, gap)?;
        }
        Ok(inserted > 0)
    }
    /// Atomically persists a batch of newly detected unrecovered frame gaps inside ONE SQLite
    /// transaction, returning only the newly inserted records (`R29-02` / `R30-01` / `R30-02` /
    /// `R31-02` / `R31-03` / `R32-01`). Any write error rolls back the entire batch and propagates directly.
    pub fn record_unrecovered_turn_frame_gaps_atomic(
        &self,
        gaps: &[StoredTurnFrameGap],
    ) -> Result<Vec<StoredTurnFrameGap>, StoreError> {
        if gaps.is_empty() {
            return Ok(Vec::new());
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now_str = Utc::now().to_rfc3339();
        let mut newly_inserted = Vec::new();
        for gap in gaps {
            if gap.turn_id.trim().is_empty() || gap.gap_start_seq > gap.gap_end_seq {
                continue;
            }
            let exp_str = gap
                .expected_frame_sha256
                .as_deref()
                .map(str::trim)
                .unwrap_or("")
                .to_ascii_lowercase();
            let rej_str = Self::filter_out_authoritative_digest(
                gap.rejected_frame_sha256
                    .as_deref()
                    .map(str::trim)
                    .unwrap_or(""),
                &exp_str,
            );
            let snap_col = gap.confirmed_open_segment.to_db_column();
            let inserted = tx.execute(
                "INSERT INTO unrecovered_turn_frame_gaps
                 (agent_id, turn_id, shim_generation_id, shim_instance_id, gap_start_seq, gap_end_seq,
                  reason, expected_frame_sha256, rejected_frame_sha256, reconcile_after_shim_seq,
                  confirmed_open_segment_json, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
                 ON CONFLICT(agent_id, turn_id, gap_start_seq, gap_end_seq) DO NOTHING",
                params![
                    gap.agent_id,
                    gap.turn_id,
                    gap.shim_generation_id,
                    gap.shim_instance_id,
                    gap.gap_start_seq as i64,
                    gap.gap_end_seq as i64,
                    gap.reason,
                    exp_str,
                    rej_str,
                    gap.reconcile_after_shim_seq as i64,
                    snap_col,
                    now_str,
                ],
            )?;
            if inserted > 0 {
                newly_inserted.push(gap.clone());
            } else {
                Self::enrich_existing_gap_metadata_in_conn(&tx, gap)?;
            }
        }
        tx.commit()?;
        Ok(newly_inserted)
    }
    /// Lists all persisted unrecovered frame gaps for `agent_id` in ascending `(turn_id, gap_start_seq)`
    /// order (`R28-02` / `R30-01` / `R30-02` / `R31-01` / `R31-02` / `R31-03` / `R32-01`).
    pub fn list_unrecovered_turn_frame_gaps(
        &self,
        agent_id: &str,
    ) -> Result<Vec<StoredTurnFrameGap>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT agent_id, turn_id, shim_generation_id, shim_instance_id,
                    gap_start_seq, gap_end_seq, reason,
                    COALESCE(expected_frame_sha256, ''),
                    COALESCE(rejected_frame_sha256, ''),
                    COALESCE(reconcile_after_shim_seq, 0),
                    confirmed_open_segment_json
             FROM unrecovered_turn_frame_gaps
             WHERE agent_id = ?1
             ORDER BY turn_id ASC, gap_start_seq ASC, gap_end_seq ASC",
        )?;
        let rows = stmt.query_map(params![agent_id], |r| {
            let reason: String = r.get(6)?;
            let exp: String = r.get(7)?;
            let rej: String = r.get(8)?;
            let rec: i64 = r.get(9)?;
            let snap_opt: Option<String> = r.get(10)?;
            let mut gap = StoredTurnFrameGap {
                agent_id: r.get(0)?,
                turn_id: r.get(1)?,
                shim_generation_id: r.get(2)?,
                shim_instance_id: r.get(3)?,
                gap_start_seq: r.get::<_, i64>(4)?.max(0) as u64,
                gap_end_seq: r.get::<_, i64>(5)?.max(0) as u64,
                reason,
                expected_frame_sha256: (!exp.trim().is_empty()).then_some(exp),
                rejected_frame_sha256: (!rej.trim().is_empty()).then_some(rej),
                reconcile_after_shim_seq: rec.max(0) as u64,
                confirmed_open_segment: GapOpenSegmentSnapshotState::from_db_column(
                    snap_opt.as_deref(),
                ),
            };
            // R31-01 / R31-03 read-side defense-in-depth: apply legacy reason fallback & remove
            // any stale self-locking authoritative digest from rejected list.
            let (exp_eff, rej_eff) = gap.effective_conflict_digests();
            gap.expected_frame_sha256 = exp_eff;
            gap.rejected_frame_sha256 = (!rej_eff.is_empty()).then(|| rej_eff.join(","));
            Ok(gap)
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
    /// Returns `true` iff `(agent_id, turn_id)` currently has at least one persisted unrecovered
    /// frame gap (R28-02).
    pub fn has_unrecovered_turn_frame_gap(
        &self,
        agent_id: &str,
        turn_id: &str,
    ) -> Result<bool, StoreError> {
        if turn_id.trim().is_empty() {
            return Ok(false);
        }
        let conn = self.read_conn()?;
        let found: bool = conn
            .query_row(
                "SELECT 1 FROM unrecovered_turn_frame_gaps
                 WHERE agent_id = ?1 AND turn_id = ?2
                 LIMIT 1",
                params![agent_id, turn_id],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        Ok(found)
    }
    /// Returns `true` iff `agent_id` still has at least one unrecovered frame gap belonging to
    /// `shim_generation_id` (or legacy empty generation).
    pub fn has_unrecovered_turn_frame_gap_for_generation(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let found: bool = conn
            .query_row(
                "SELECT 1 FROM unrecovered_turn_frame_gaps
                 WHERE agent_id = ?1
                   AND (shim_generation_id = '' OR shim_generation_id = ?2)
                 LIMIT 1",
                params![agent_id, shim_generation_id],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        Ok(found)
    }
    /// Clears persisted unrecovered frame gaps strictly scoped to `(agent_id, turn_id,
    /// shim_generation_id, shim_instance_id)` covered by a verified contiguous interval
    /// `[covered_start, covered_end]` (`R28-02` / `R29-06`). Refuses to match or delete rows when
    /// `shim_generation_id` or `shim_instance_id` is empty or differs, isolating physical instances.
    pub fn clear_unrecovered_turn_frame_gap_covered(
        &self,
        agent_id: &str,
        turn_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        covered_start: u64,
        covered_end: u64,
    ) -> Result<usize, StoreError> {
        let tid = turn_id.trim();
        let sgen = shim_generation_id.trim();
        let sinst = shim_instance_id.trim();
        if tid.is_empty() || sgen.is_empty() || sinst.is_empty() || covered_start > covered_end {
            return Ok(0);
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let deleted = conn.execute(
            "DELETE FROM unrecovered_turn_frame_gaps
             WHERE agent_id = ?1
               AND turn_id = ?2
               AND shim_generation_id = ?3
               AND shim_instance_id = ?4
               AND gap_start_seq >= ?5
               AND gap_end_seq <= ?6",
            params![
                agent_id,
                tid,
                sgen,
                sinst,
                covered_start as i64,
                covered_end as i64
            ],
        )?;
        Ok(deleted)
    }
    /// Atomically replaces a previously truncated gap turn's post-watermark (`source_shim_seq >
    /// reconcile_after_shim_seq`) assistant/thinking draft with its complete verified rebuild,
    /// verifies every persisted conflict digest before deleting the exact matching `(agent_id,
    /// turn_id, shim_generation_id, shim_instance_id, gap_start_seq, gap_end_seq)` rows, and
    /// optionally advances the generation-scoped shim cursor inside ONE SQLite transaction
    /// (`R29-04` / `R29-06` / `R30-01` / `R30-02`). Any earlier confirmed segments and tool rows
    /// (`source_shim_seq <= reconcile_after_shim_seq`) and their FTS entries are NEVER touched;
    /// any error rolls back everything cleanly.
    #[allow(clippy::too_many_arguments)]
    pub fn commit_rebuilt_gap_turn_atomic(
        &self,
        agent_id: &str,
        turn_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        covered_gaps: &[(u64, u64)],
        reconcile_after_shim_seq: u64,
        verified_gap_digests: &[VerifiedGapDigest],
        confirmed_open_segment: Option<&ConfirmedOpenSegmentSnapshot>,
        staged_events: &[(TimelinePayload, u64)],
        advance_cursor_to: Option<u64>,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        let tid = turn_id.trim();
        let sgen = shim_generation_id.trim();
        let sinst = shim_instance_id.trim();
        if tid.is_empty() || sgen.is_empty() || sinst.is_empty() || covered_gaps.is_empty() {
            return Err(StoreError::InvalidArgument(
                "commit_rebuilt_gap_turn_atomic requires non-empty turn_id, shim_generation_id, shim_instance_id, and covered_gaps".into(),
            ));
        }
        // R31-02 safety invariant: if a confirmed open segment crossed the gap watermark, any
        // rebuilt AssistantMessage carrying that item_id MUST preserve its exact confirmed prefix!
        if let Some(snap) = confirmed_open_segment {
            for (payload, _) in staged_events {
                if let TimelinePayload::AssistantMessage { item_id, text, .. } = payload
                    && item_id == &snap.item_id
                    && !text.starts_with(&snap.confirmed_text)
                {
                    return Err(StoreError::InvalidArgument(format!(
                        "rebuilt segment `{item_id}` for turn `{tid}` lost confirmed prefix (expected prefix len {}, got total len {})",
                        snap.confirmed_text.len(),
                        text.len()
                    )));
                }
            }
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        // 1. Verify persisted conflict frame digests (R30-01 / R31-01 / R31-03) and delete ONLY
        //    the exact matching gap rows for this physical shim instance & generation.
        for &(gs, ge) in covered_gaps {
            let persisted_row: Option<(String, String, String)> = tx
                .query_row(
                    "SELECT reason,
                            COALESCE(expected_frame_sha256, ''),
                            COALESCE(rejected_frame_sha256, '')
                     FROM unrecovered_turn_frame_gaps
                     WHERE agent_id = ?1
                       AND turn_id = ?2
                       AND shim_generation_id = ?3
                       AND shim_instance_id = ?4
                       AND gap_start_seq = ?5
                       AND gap_end_seq = ?6",
                    params![agent_id, tid, sgen, sinst, gs as i64, ge as i64],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()?;
            if let Some((reason, exp, rej)) = persisted_row {
                let probe = StoredTurnFrameGap {
                    agent_id: agent_id.to_string(),
                    turn_id: tid.to_string(),
                    shim_generation_id: sgen.to_string(),
                    shim_instance_id: sinst.to_string(),
                    gap_start_seq: gs,
                    gap_end_seq: ge,
                    reason,
                    expected_frame_sha256: (!exp.trim().is_empty()).then_some(exp),
                    rejected_frame_sha256: (!rej.trim().is_empty()).then_some(rej),
                    reconcile_after_shim_seq,
                    confirmed_open_segment: GapOpenSegmentSnapshotState::LegacyMissing,
                };
                if probe.is_conflict_gap() {
                    let Some(vd) = verified_gap_digests.iter().find(|d| d.seq == gs) else {
                        return Err(StoreError::InvalidArgument(format!(
                            "missing verified conflict frame digest at seq {gs} for turn `{tid}`"
                        )));
                    };
                    if !probe.digest_satisfies(&vd.frame_sha256, vd.from_live_ring) {
                        return Err(StoreError::InvalidArgument(format!(
                            "conflict frame digest mismatch at seq {gs} for turn `{tid}` (candidate={}, from_live_ring={})",
                            vd.frame_sha256, vd.from_live_ring
                        )));
                    }
                }
            }
            tx.execute(
                "DELETE FROM unrecovered_turn_frame_gaps
                 WHERE agent_id = ?1
                   AND turn_id = ?2
                   AND shim_generation_id = ?3
                   AND shim_instance_id = ?4
                   AND gap_start_seq = ?5
                   AND gap_end_seq = ?6",
                params![agent_id, tid, sgen, sinst, gs as i64, ge as i64],
            )?;
        }

        // 2. Refuse to finalize if ANY unrecovered gap row still remains for `(agent_id, tid)`.
        let remaining_turn_gap: bool = tx
            .query_row(
                "SELECT 1 FROM unrecovered_turn_frame_gaps
                 WHERE agent_id = ?1 AND turn_id = ?2
                 LIMIT 1",
                params![agent_id, tid],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        if remaining_turn_gap {
            return Err(StoreError::InvalidArgument(format!(
                "turn `{tid}` still has uncovered persisted frame gaps; aborting atomic rebuild"
            )));
        }

        // 2b. R32-01 defense-in-depth transaction invariant: BEFORE mutating or deleting ANY row
        //     in `timeline_events`, inspect ALL open (`streaming == true`) assistant_message rows
        //     for `(agent_id, tid)`. ANY open row whose `first_source_shim_seq <=
        //     reconcile_after_shim_seq` OR missing/NULL `first_source_shim_seq` (`<= 0`) MUST be
        //     explicitly bound to a verified `confirmed_open_segment` snapshot whose replacement in
        //     `staged_events` preserves `snap.confirmed_text` as an exact prefix! Otherwise refuse
        //     and roll back the entire SQLite transaction so pre-gap confirmed text is NEVER lost.
        if reconcile_after_shim_seq > 0 {
            let open_rows: Vec<(i64, Option<String>, i64, String)> = {
                let mut open_chk_stmt = tx.prepare(
                    "SELECT seq, coalesce_key, COALESCE(first_source_shim_seq, 0), payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND turn_id = ?2
                       AND event_type = 'assistant_message'
                       AND (source_shim_gen = '' OR source_shim_gen = ?3)
                     ORDER BY seq ASC",
                )?;
                let mapped = open_chk_stmt.query_map(params![agent_id, tid, sgen], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
                })?;
                let mut rows = Vec::new();
                for row in mapped {
                    rows.push(row?);
                }
                rows
            };
            for (row_seq, row_ckey, raw_first, row_payload_json) in open_rows {
                let Ok(TimelinePayload::AssistantMessage {
                    item_id: row_item_id,
                    streaming: true,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&row_payload_json)
                else {
                    continue;
                };
                if row_item_id.ends_with("__reconcile_replay") {
                    continue;
                }
                if raw_first <= 0 || (raw_first as u64) <= reconcile_after_shim_seq {
                    let bound_snap = confirmed_open_segment.filter(|s| {
                        s.item_id == row_item_id
                            || row_ckey.as_deref()
                                == Some(format!("item_id:{}", s.item_id).as_str())
                    });
                    let Some(snap) = bound_snap else {
                        return Err(StoreError::InvalidArgument(format!(
                            "refusing atomic gap rebuild for turn `{tid}`: open assistant row seq={row_seq} (`{row_item_id}`, first_source_shim_seq={raw_first}) straddles/predates watermark {reconcile_after_shim_seq} without verified confirmed_open_segment snapshot"
                        )));
                    };
                    let has_valid_replacement = staged_events.iter().any(|(p, _)| {
                        matches!(
                            p,
                            TimelinePayload::AssistantMessage { item_id, text, .. }
                                if item_id == &snap.item_id && text.starts_with(&snap.confirmed_text)
                        )
                    });
                    if !has_valid_replacement {
                        return Err(StoreError::InvalidArgument(format!(
                            "refusing atomic gap rebuild for turn `{tid}`: staged rebuild lacks prefix-preserving replacement for protected open segment `{}`",
                            snap.item_id
                        )));
                    }
                }
            }
        }

        // 3. Collect ONLY damaged/unconfirmed assistant & thinking rows strictly AFTER
        //    `reconcile_after_shim_seq` (`R30-02`), plus any confirmed cross-gap open segment
        //    (`R31-02`, marked `protected_confirmed_prefix = true` so it updates in place with its
        //    original `seq`/`item_id` and is NEVER deleted as obsolete!). Confirmed finalized pre-
        //    gap segments and tool rows (`<= reconcile_after_shim_seq`) and their FTS entries are
        //    NEVER overwritten, deleted, or re-indexed!
        struct ExistingDraftRow {
            seq: i64,
            epoch: u32,
            timestamp: String,
            coalesce_key: Option<String>,
            event_type: String,
            reused: bool,
            protected_confirmed_prefix: bool,
        }
        let mut existing_rows: Vec<ExistingDraftRow> = {
            let mut stmt = tx.prepare(
                "SELECT seq, epoch, timestamp, coalesce_key, COALESCE(event_type, '')
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND turn_id = ?2
                   AND event_type IN ('assistant_message', 'assistant_thinking')
                   AND (source_shim_gen = '' OR source_shim_gen = ?4)
                   AND (
                        source_shim_seq > ?3
                        OR (?3 = 0 AND source_shim_seq = 0)
                   )
                 ORDER BY seq ASC",
            )?;
            let mapped = stmt.query_map(
                params![agent_id, tid, reconcile_after_shim_seq as i64, sgen],
                |r| {
                    Ok(ExistingDraftRow {
                        seq: r.get::<_, i64>(0)?,
                        epoch: r.get::<_, i64>(1)? as u32,
                        timestamp: r.get::<_, String>(2)?,
                        coalesce_key: r.get::<_, Option<String>>(3)?,
                        event_type: r.get::<_, String>(4)?,
                        reused: false,
                        protected_confirmed_prefix: false,
                    })
                },
            )?;
            let mut out = Vec::new();
            for row in mapped {
                out.push(row?);
            }
            out
        };
        if let Some(snap) = confirmed_open_segment {
            let snap_ckey = format!("item_id:{}", snap.item_id);
            let mut found = false;
            for r in &mut existing_rows {
                if r.coalesce_key.as_deref() == Some(snap_ckey.as_str())
                    || (snap.timeline_seq > 0 && r.seq == snap.timeline_seq as i64)
                {
                    r.protected_confirmed_prefix = true;
                    found = true;
                }
            }
            if !found {
                let extra: Option<ExistingDraftRow> = tx
                    .query_row(
                        "SELECT seq, epoch, timestamp, coalesce_key, COALESCE(event_type, '')
                         FROM timeline_events
                         WHERE agent_id = ?1
                           AND turn_id = ?2
                           AND coalesce_key = ?3
                         ORDER BY seq ASC
                         LIMIT 1",
                        params![agent_id, tid, snap_ckey],
                        |r| {
                            Ok(ExistingDraftRow {
                                seq: r.get::<_, i64>(0)?,
                                epoch: r.get::<_, i64>(1)? as u32,
                                timestamp: r.get::<_, String>(2)?,
                                coalesce_key: r.get::<_, Option<String>>(3)?,
                                event_type: r.get::<_, String>(4)?,
                                reused: false,
                                protected_confirmed_prefix: true,
                            })
                        },
                    )
                    .optional()?;
                if let Some(row) = extra {
                    existing_rows.push(row);
                    existing_rows.sort_by_key(|r| r.seq);
                }
            }
        }

        let now_str = Utc::now().to_rfc3339();
        let rebuilt_first_seq = if reconcile_after_shim_seq > 0 {
            reconcile_after_shim_seq.saturating_add(1)
        } else {
            covered_gaps.iter().map(|(lo, _)| *lo).min().unwrap_or(0)
        };
        let mut committed_events: Vec<TimelineEvent> = Vec::with_capacity(staged_events.len());
        let mut bumped_epoch = false;

        for (payload, src_seq) in staged_events {
            if reconcile_after_shim_seq > 0 && *src_seq > 0 && *src_seq <= reconcile_after_shim_seq
            {
                continue;
            }
            let ev_type = payload_event_type(payload);
            let ckey = coalesce_key(payload);
            let matched_idx = if matches!(
                payload,
                TimelinePayload::AssistantMessage { .. }
                    | TimelinePayload::AssistantThinking { .. }
            ) && let Some(ref ck) = ckey
            {
                existing_rows.iter().position(|r| {
                    !r.reused
                        && r.event_type == ev_type
                        && r.coalesce_key.as_deref() == Some(ck.as_str())
                })
            } else {
                None
            };

            if let Some(idx) = matched_idx {
                existing_rows[idx].reused = true;
                let ex_seq = existing_rows[idx].seq;
                let ex_epoch = existing_rows[idx].epoch;
                let ex_ts = existing_rows[idx].timestamp.clone();
                let payload_json = serde_json::to_string(payload)?;
                let snap_first = confirmed_open_segment
                    .filter(|s| {
                        ckey.as_deref() == Some(format!("item_id:{}", s.item_id).as_str())
                            && s.first_source_shim_seq > 0
                    })
                    .map(|s| s.first_source_shim_seq);
                let eff_first = if let Some(sf) = snap_first {
                    sf
                } else if rebuilt_first_seq > 0 && (*src_seq == 0 || rebuilt_first_seq <= *src_seq)
                {
                    rebuilt_first_seq
                } else {
                    *src_seq
                };
                tx.execute(
                    "UPDATE timeline_events
                     SET payload_json = ?1,
                         source_shim_seq = ?2,
                         source_shim_gen = ?3,
                         first_source_shim_seq = ?4
                     WHERE seq = ?5",
                    params![
                        payload_json,
                        *src_seq as i64,
                        sgen,
                        eff_first as i64,
                        ex_seq
                    ],
                )?;
                search::delete_daemon_fts_by_seqs(&tx, &[ex_seq])?;
                search::sync_daemon_fts_upsert(&tx, ex_seq, agent_id, payload)?;
                bumped_epoch = true;
                committed_events.push(TimelineEvent {
                    seq: ex_seq as u64,
                    epoch: ex_epoch,
                    agent_id: agent_id.to_string(),
                    turn_id: Some(tid.to_string()),
                    timestamp: parse_ts(&ex_ts),
                    payload: payload.clone(),
                });
            } else {
                let (saved_ev, mutated) = self.append_timeline_event_in_tx_with_shim_source(
                    &tx,
                    agent_id,
                    1,
                    Some(tid),
                    payload.clone(),
                    if *src_seq > 0 {
                        Some((*src_seq, sgen))
                    } else {
                        None
                    },
                )?;
                if mutated {
                    committed_events.push(saved_ev);
                }
            }
        }

        let obsolete_seqs: Vec<i64> = existing_rows
            .iter()
            .filter(|r| !r.reused && !r.protected_confirmed_prefix)
            .map(|r| r.seq)
            .collect();
        if !obsolete_seqs.is_empty() {
            search::delete_daemon_fts_by_seqs(&tx, &obsolete_seqs)?;
            for seq in &obsolete_seqs {
                tx.execute("DELETE FROM timeline_events WHERE seq = ?1", params![seq])?;
            }
            bumped_epoch = true;
        }
        if bumped_epoch {
            tx.execute(
                "UPDATE agents
                 SET timeline_epoch = timeline_epoch + 1, updated_at = ?1
                 WHERE agent_id = ?2",
                params![now_str, agent_id],
            )?;
        }

        // 4. Advance generation-scoped shim cursor inside the SAME transaction ONLY when zero
        //    remaining unrecovered frame gaps exist for this generation.
        let remaining_gen_gap: bool = tx
            .query_row(
                "SELECT 1 FROM unrecovered_turn_frame_gaps
                 WHERE agent_id = ?1
                   AND (shim_generation_id = '' OR shim_generation_id = ?2)
                 LIMIT 1",
                params![agent_id, sgen],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        let cursor_advanced = if !remaining_gen_gap
            && let Some(target_seq) = advance_cursor_to
            && target_seq > 0
        {
            Self::set_agent_shim_cursor_for_generation_in_tx(&tx, agent_id, sgen, target_seq)?
        } else {
            false
        };

        tx.commit()?;
        Ok((committed_events, cursor_advanced))
    }
    /// Ensures a reattaching shim inherits its persisted `shim_cursor_generation` (or promotes a
    /// legacy empty generation to `fallback_generation_id` without clearing the cursor) inside ONE
    /// SQLite transaction, returning `(existing_cursor, effective_generation_id)` (R14-03).
    pub fn ensure_agent_shim_generation(
        &self,
        agent_id: &str,
        fallback_generation_id: &str,
    ) -> Result<(Option<u64>, String), StoreError> {
        let key = format!("shim_cursor:{agent_id}");
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let existing_gen: Option<String> = tx
            .query_row(
                "SELECT COALESCE(shim_cursor_generation, '') FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        let effective_gen = match existing_gen {
            Some(g) if !g.is_empty() => g,
            Some(_) => {
                tx.execute(
                    "UPDATE agents SET shim_cursor_generation = ?1 WHERE agent_id = ?2",
                    params![fallback_generation_id, agent_id],
                )?;
                fallback_generation_id.to_string()
            }
            None => fallback_generation_id.to_string(),
        };
        let seq = tx
            .query_row(
                "SELECT value_json FROM host_kv WHERE key = ?1",
                params![key],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .and_then(|s| serde_json::from_str::<u64>(&s).ok());
        tx.commit()?;
        Ok((seq, effective_gen))
    }
    pub(crate) fn set_agent_shim_cursor_for_generation_in_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        expected_generation_id: &str,
        seq: u64,
    ) -> Result<bool, StoreError> {
        let key = format!("shim_cursor:{agent_id}");
        let val = serde_json::to_string(&seq)?;
        let now_ms = Utc::now().timestamp_millis();
        let current_gen: Option<String> = tx
            .query_row(
                "SELECT COALESCE(shim_cursor_generation, '') FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        let Some(current_gen) = current_gen else {
            return Ok(false);
        };
        if current_gen != expected_generation_id {
            return Ok(false);
        }
        let current_seq = tx
            .query_row(
                "SELECT value_json FROM host_kv WHERE key = ?1",
                params![key],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .and_then(|s| serde_json::from_str::<u64>(&s).ok())
            .unwrap_or(0);
        if current_seq >= seq {
            return Ok(false);
        }
        tx.execute(
            "INSERT INTO host_kv (key, value_json, updated_at_ms)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = excluded.updated_at_ms",
            params![key, val, now_ms],
        )?;
        // R21-05 / N22-01: Whenever the continuous confirmed cursor advances cleanly on a known
        // shim generation, backfill `(source_shim_gen, source_shim_seq)` ONLY on still-open
        // (`streaming = true`) unsequenced (`source_shim_seq = 0`) legacy `assistant_message` rows
        // using the dedicated partial index `idx_timeline_events_unseq_open_assistant`, completely
        // skipping already-finalized legacy history so cursor advancement stays O(open_segments).
        if !expected_generation_id.is_empty() && seq > 0 {
            let unseq_open_seqs: Vec<i64> = {
                let mut stmt = tx.prepare_cached(
                    "SELECT seq, payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'assistant_message'
                       AND source_shim_seq = 0
                       AND json_extract(payload_json, '$.streaming') = 1",
                )?;
                let mut hits = Vec::new();
                let rows = stmt.query_map(params![agent_id], |r| {
                    Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
                })?;
                for row in rows.flatten() {
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        streaming: true,
                        ..
                    }) = serde_json::from_str::<TimelinePayload>(&row.1)
                        && !item_id.ends_with("__reconcile_replay")
                    {
                        let is_ambig: bool = tx
                            .query_row(
                                "SELECT EXISTS(
                                    SELECT 1 FROM ambiguous_legacy_segments
                                    WHERE agent_id = ?1 AND item_id = ?2
                                )",
                                params![agent_id, item_id],
                                |r| r.get(0),
                            )
                            .unwrap_or(false);
                        if !is_ambig {
                            hits.push(row.0);
                        }
                    }
                }
                hits
            };
            for row_seq in unseq_open_seqs {
                tx.execute(
                    "UPDATE timeline_events
                     SET source_shim_seq = ?1, source_shim_gen = ?2
                     WHERE agent_id = ?3 AND seq = ?4 AND source_shim_seq = 0",
                    params![seq as i64, expected_generation_id, agent_id, row_seq],
                )?;
            }
            // R34-01: Prune resolved JSON-RPC bindings strictly AFTER the continuous confirmed
            // shim cursor advances past `resolved_at_shim_seq` AND zero unrecovered frame gaps
            // remain for the generation / turn (so gap-affected turns & in-flight control RPCs
            // retain authoritative RPC ownership across every cold reattach & gap rebuild).
            tx.execute(
                "DELETE FROM shim_rpc_bindings
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND resolved_at_shim_seq > 0
                   AND resolved_at_shim_seq <= ?3
                   AND (
                       (kind = 'control' AND NOT EXISTS (
                           SELECT 1 FROM unrecovered_turn_frame_gaps g
                           WHERE g.agent_id = shim_rpc_bindings.agent_id
                             AND g.shim_generation_id = shim_rpc_bindings.shim_generation_id
                       ))
                       OR (kind = 'prompt' AND NOT EXISTS (
                           SELECT 1 FROM unrecovered_turn_frame_gaps g
                           WHERE g.agent_id = shim_rpc_bindings.agent_id
                             AND g.shim_generation_id = shim_rpc_bindings.shim_generation_id
                             AND (shim_rpc_bindings.turn_id = '' OR g.turn_id = shim_rpc_bindings.turn_id)
                       ))
                   )",
                params![agent_id, expected_generation_id, seq as i64],
            )?;
        }
        Ok(true)
    }
    /// Conditionally advances `agent_id`'s shim cursor to `seq` inside ONE SQLite transaction
    /// ONLY when `agents.shim_cursor_generation == expected_generation_id` AND the persisted
    /// cursor is strictly `< seq` (R14-03). Returns `Ok(true)` when advanced, `Ok(false)` when
    /// rejected due to generation mismatch or non-advancing sequence.
    pub fn set_agent_shim_cursor_for_generation(
        &self,
        agent_id: &str,
        expected_generation_id: &str,
        seq: u64,
    ) -> Result<bool, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let advanced = Self::set_agent_shim_cursor_for_generation_in_tx(
            &tx,
            agent_id,
            expected_generation_id,
            seq,
        )?;
        if advanced {
            tx.commit()?;
        }
        Ok(advanced)
    }
    /// Infers the active `turn_id` to rehydrate when cold-reattaching a surviving shim (R14-02):
    /// 1. Explicit foreground active status (`Running` / `AwaitingPermission` / active `AutonomousWakeup`);
    /// 2. Delivered-but-unfinalized `pending_prompt_dispatches` row (e.g. Phase C1 failed before restart);
    /// 3. Latest `UserPrompt` (or open `streaming=true` `AssistantMessage`) with no subsequent settled
    ///    `StatusChanged(Idle | Closed | Error)` event.
    pub fn infer_reattach_active_turn_id(
        &self,
        agent_id: &str,
        status: &AgentStatus,
    ) -> Option<String> {
        self.infer_reattach_active_turn_id_excluding(
            agent_id,
            status,
            &std::collections::HashSet::new(),
        )
    }
    /// Variant of [`Self::infer_reattach_active_turn_id`] that additionally skips unstarted turns
    /// (`pending_prompt_dispatches` or `UserPrompt` with no `Running` status / streaming output
    /// yet) whose shim `dispatched_after_seq > confirmed_shim_cursor` (R25-02), preventing cold
    /// reattach after an early retry from prematurely binding unread pre-D frames to turn D while
    /// preserving already-live running turns (e.g. R20-04 live turn B during historical A replay).
    pub fn infer_reattach_active_turn_id_excluding(
        &self,
        agent_id: &str,
        status: &AgentStatus,
        excluded_turn_ids: &std::collections::HashSet<String>,
    ) -> Option<String> {
        match status {
            AgentStatus::Running { turn_id } | AgentStatus::AwaitingPermission { turn_id, .. }
                if !turn_id.is_empty() =>
            {
                return Some(turn_id.clone());
            }
            AgentStatus::AutonomousWakeup { turn_id, .. }
                if !status.is_background_waiting() && !turn_id.is_empty() =>
            {
                return Some(turn_id.clone());
            }
            _ => {}
        }
        if let Ok(Some(disp)) = self.get_latest_delivered_pending_prompt_dispatch(agent_id)
            && !disp.turn_id.is_empty()
            && !excluded_turn_ids.contains(&disp.turn_id)
        {
            return Some(disp.turn_id);
        }
        let deferred_turn_ids: std::collections::HashSet<String> = self
            .list_driver_deferred_prompts(agent_id)
            .unwrap_or_default()
            .into_iter()
            .map(|d| d.turn_id)
            .collect();
        let recent = self.fetch_recent_timeline(agent_id, 40).ok()?;
        let mut saw_settled_status = false;
        for ev in recent.iter().rev() {
            match &ev.payload {
                TimelinePayload::StatusChanged { status: st }
                    if matches!(
                        st,
                        AgentStatus::Idle | AgentStatus::Closed | AgentStatus::Error { .. }
                    ) || st.is_background_waiting() =>
                {
                    saw_settled_status = true;
                }
                TimelinePayload::AssistantMessage {
                    streaming: true, ..
                } => {
                    if !saw_settled_status
                        && let Some(ref tid) = ev.turn_id
                        && !tid.is_empty()
                        && !deferred_turn_ids.contains(tid)
                        && !excluded_turn_ids.contains(tid)
                    {
                        return Some(tid.clone());
                    }
                }
                TimelinePayload::UserPrompt { .. } => {
                    if !saw_settled_status
                        && let Some(ref tid) = ev.turn_id
                        && !tid.is_empty()
                    {
                        // R24-01 / R25-02: Skip prompts still in `driver_deferred_prompts` OR
                        // dispatched strictly after `confirmed_shim_cursor` (`excluded_turn_ids`).
                        if deferred_turn_ids.contains(tid) || excluded_turn_ids.contains(tid) {
                            continue;
                        }
                        return Some(tid.clone());
                    }
                    break;
                }
                _ => {}
            }
        }
        None
    }
    /// Returns the most recently committed `UserPrompt` `turn_id` for `agent_id` whose `turn_id`
    /// is NOT in `excluded_turn_ids` (e.g. future-dispatched turns with
    /// `dispatched_after_seq > confirmed_shim_cursor`) and NOT in `driver_deferred_prompts`
    /// (R26-02). Used on `Idle` cold reattach to seed `current_live_turn_by_agent` with the prior
    /// settled turn A (matching live non-restarted daemons) so late pre-D frames replayed before
    /// D's `dispatched_after_seq` inherit `turn_id = Some(A)` instead of `None`.
    pub fn latest_committed_turn_id_excluding(
        &self,
        agent_id: &str,
        excluded_turn_ids: &std::collections::HashSet<String>,
    ) -> Option<String> {
        let deferred_turn_ids: std::collections::HashSet<String> = self
            .list_driver_deferred_prompts(agent_id)
            .unwrap_or_default()
            .into_iter()
            .map(|d| d.turn_id)
            .collect();
        let recent = self.fetch_recent_timeline(agent_id, 60).ok()?;
        for ev in recent.iter().rev() {
            if matches!(ev.payload, TimelinePayload::UserPrompt { .. })
                && let Some(ref tid) = ev.turn_id
                && !tid.is_empty()
                && !excluded_turn_ids.contains(tid)
                && !deferred_turn_ids.contains(tid)
            {
                return Some(tid.clone());
            }
        }
        None
    }
    /// Returns `true` if `timeline_events` already holds a finalized (`streaming == false`)
    /// `AssistantMessage` row for `(agent_id, turn_id)` (R16-01).
    pub fn has_finalized_assistant_message_for_turn(&self, agent_id: &str, turn_id: &str) -> bool {
        if turn_id.trim().is_empty() {
            return false;
        }
        let Ok(conn) = self.read_conn() else {
            return false;
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT payload_json
             FROM timeline_events
             WHERE agent_id = ?1 AND turn_id = ?2 AND event_type = 'assistant_message'",
        ) else {
            return false;
        };
        if let Ok(rows) = stmt.query_map(params![agent_id, turn_id], |r| r.get::<_, String>(0)) {
            for payload_json in rows.flatten() {
                if let Ok(TimelinePayload::AssistantMessage {
                    streaming: false, ..
                }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                {
                    return true;
                }
            }
        }
        false
    }
    /// Lists every `turn_id` for `agent_id` that is provably finalized in SQLite (excluding the
    /// currently live/busy turn in `agents.status_json`, any unfinalized `pending_prompt_dispatches`
    /// turn, and any turn with an open streaming segment or open running tool call), so cold
    /// reattach never re-activates or overwrites already-settled historical turns when replaying a
    /// lagged shim cursor or ring gap — while preserving multi-segment tool-call turns that are
    /// still in flight (R17-01).
    pub fn list_settled_turn_ids(&self, agent_id: &str) -> std::collections::HashSet<String> {
        self.try_list_settled_turn_ids(agent_id).unwrap_or_default()
    }
    /// Fallible version of [`Self::list_settled_turn_ids`] so cold-reattach callers fail closed
    /// on SQLite lock/query errors instead of treating an empty set as "every historical turn is
    /// unsettled".
    ///
    /// Tracks tool calls globally by `call_id` (so background tools such as `Run schedule` that
    /// open in `turn_A` and complete later in `bgwait_*` or `turn_B` cleanly clear `turn_A`),
    /// consults the authoritative `turn_lifecycle` table, and honors explicit foreground ending
    /// statuses (`ended_by_status`) over stale orphaned background tool records while still
    /// preserving in-flight multi-segment turns, unfinalized `pending_prompt_dispatches`, and
    /// `unrecovered_turn_frame_gaps`.
    pub fn try_list_settled_turn_ids(
        &self,
        agent_id: &str,
    ) -> Result<std::collections::HashSet<String>, StoreError> {
        let mut out = std::collections::HashSet::new();
        let conn = self.read_conn()?;
        let live_busy_turn_id: Option<String> = conn
            .query_row(
                "SELECT status_json FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .and_then(|s| serde_json::from_str::<AgentStatus>(&s).ok())
            .and_then(|st| match st {
                AgentStatus::Running { turn_id }
                | AgentStatus::AwaitingPermission { turn_id, .. }
                    if !turn_id.trim().is_empty() =>
                {
                    Some(turn_id)
                }
                AgentStatus::AutonomousWakeup { ref turn_id, .. }
                    if !st.is_background_waiting() && !turn_id.trim().is_empty() =>
                {
                    Some(turn_id.clone())
                }
                _ => None,
            });
        let mut unfinalized_turns: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        {
            let mut stmt =
                conn.prepare("SELECT turn_id FROM pending_prompt_dispatches WHERE agent_id = ?1")?;
            let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;
            for tid in rows {
                let tid = tid?;
                if !tid.trim().is_empty() {
                    unfinalized_turns.insert(tid);
                }
            }
        }
        let mut gap_turns: std::collections::HashSet<String> = std::collections::HashSet::new();
        {
            let mut stmt = conn.prepare(
                "SELECT DISTINCT turn_id FROM unrecovered_turn_frame_gaps WHERE agent_id = ?1",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;
            for tid in rows {
                let tid = tid?;
                if !tid.trim().is_empty() {
                    gap_turns.insert(tid);
                }
            }
        }
        let mut ended_lifecycle_turns: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        {
            let mut stmt = conn.prepare(
                "SELECT turn_id FROM turn_lifecycle
                 WHERE agent_id = ?1 AND state = 'ended'",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;
            for tid in rows {
                let tid = tid?;
                if !tid.trim().is_empty() {
                    ended_lifecycle_turns.insert(tid);
                }
            }
        }
        let mut stmt = conn.prepare(
            "SELECT turn_id, event_type, payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type IN ('assistant_message', 'status_changed', 'tool_call')
             ORDER BY seq ASC",
        )?;
        let mut has_finalized_assistant: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        let mut ended_by_status: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        let mut seen_turns: Vec<String> = Vec::new();
        let mut seen_turn_set: std::collections::HashSet<String> = std::collections::HashSet::new();
        let mut open_streaming_by_turn: HashMap<String, std::collections::HashSet<String>> =
            HashMap::new();
        let mut open_tools_by_turn: HashMap<String, std::collections::HashSet<String>> =
            HashMap::new();
        // Global `call_id -> opening turns` and `task_id -> call_ids` indexes so cross-turn AND
        // cross-`call_id` completions (e.g. a `Run schedule` opened as `(call_id=A, task_id=T)` in
        // `turn_A` and completed later as `(call_id=B, task_id=T)` in `bgwait_*`) cleanly clear `turn_A`.
        let mut open_tools_by_call_id: HashMap<String, std::collections::HashSet<String>> =
            HashMap::new();
        let mut open_call_ids_by_task_id: HashMap<String, std::collections::HashSet<String>> =
            HashMap::new();
        let mut current_turn: Option<String> = None;

        {
            let rows = stmt.query_map(params![agent_id], |r| {
                Ok((
                    r.get::<_, Option<String>>(0)?,
                    r.get::<_, Option<String>>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })?;
            for row in rows {
                let (turn_id_opt, event_type_opt, payload_json) = row?;
                let tid = turn_id_opt
                    .as_deref()
                    .map(str::trim)
                    .filter(|t| !t.is_empty())
                    .map(ToOwned::to_owned);
                match event_type_opt.as_deref() {
                    Some("assistant_message") => {
                        if let Some(tid) = tid
                            && let Ok(TimelinePayload::AssistantMessage {
                                item_id, streaming, ..
                            }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                        {
                            if seen_turn_set.insert(tid.clone()) {
                                seen_turns.push(tid.clone());
                            }
                            current_turn = Some(tid.clone());
                            if streaming {
                                if !item_id.is_empty() {
                                    open_streaming_by_turn
                                        .entry(tid)
                                        .or_default()
                                        .insert(item_id);
                                }
                            } else {
                                if !item_id.is_empty()
                                    && let Some(set) = open_streaming_by_turn.get_mut(&tid)
                                {
                                    set.remove(&item_id);
                                }
                                has_finalized_assistant.insert(tid);
                            }
                        }
                    }
                    Some("tool_call") => {
                        if let Ok(TimelinePayload::ToolCall {
                            call_id,
                            status,
                            background_task,
                            ..
                        }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                        {
                            let bg_task_id = background_task
                                .as_ref()
                                .and_then(|b| b.task_id.as_deref())
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(ToOwned::to_owned);
                            if status == ToolCallStatus::Running {
                                if let Some(tid) = tid {
                                    if seen_turn_set.insert(tid.clone()) {
                                        seen_turns.push(tid.clone());
                                    }
                                    current_turn = Some(tid.clone());
                                    if !call_id.is_empty() {
                                        open_tools_by_turn
                                            .entry(tid.clone())
                                            .or_default()
                                            .insert(call_id.clone());
                                        open_tools_by_call_id
                                            .entry(call_id.clone())
                                            .or_default()
                                            .insert(tid);
                                        if let Some(ref task_id) = bg_task_id {
                                            open_call_ids_by_task_id
                                                .entry(task_id.clone())
                                                .or_default()
                                                .insert(call_id);
                                        }
                                    }
                                }
                            } else {
                                if let Some(ref tid) = tid {
                                    if seen_turn_set.insert(tid.clone()) {
                                        seen_turns.push(tid.clone());
                                    }
                                    current_turn = Some(tid.clone());
                                    if let Some(set) = open_tools_by_turn.get_mut(tid) {
                                        set.remove(&call_id);
                                    }
                                }
                                let mut cids_to_clear = vec![call_id.clone()];
                                if let Some(ref task_id) = bg_task_id
                                    && let Some(linked) = open_call_ids_by_task_id.remove(task_id)
                                {
                                    cids_to_clear.extend(linked);
                                }
                                for cid in cids_to_clear {
                                    if let Some(owners) = open_tools_by_call_id.remove(&cid) {
                                        for owner_tid in owners {
                                            if let Some(set) =
                                                open_tools_by_turn.get_mut(&owner_tid)
                                            {
                                                set.remove(&cid);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Some("status_changed") => {
                        if let Ok(TimelinePayload::StatusChanged { status }) =
                            serde_json::from_str::<TimelinePayload>(&payload_json)
                        {
                            match status {
                                AgentStatus::Idle
                                | AgentStatus::Closed
                                | AgentStatus::Error { .. } => {
                                    if let Some(prev) = current_turn.take() {
                                        ended_by_status.insert(prev);
                                    }
                                    for t in &seen_turns {
                                        ended_by_status.insert(t.clone());
                                    }
                                }
                                AgentStatus::Running { turn_id: next_tid }
                                | AgentStatus::AwaitingPermission {
                                    turn_id: next_tid, ..
                                } if !next_tid.trim().is_empty() => {
                                    if let Some(prev) = current_turn.as_ref()
                                        && prev != &next_tid
                                    {
                                        ended_by_status.insert(prev.clone());
                                    }
                                    ended_by_status.remove(&next_tid);
                                    if seen_turn_set.insert(next_tid.clone()) {
                                        seen_turns.push(next_tid.clone());
                                    }
                                    current_turn = Some(next_tid);
                                }
                                AgentStatus::AutonomousWakeup { ref turn_id, .. }
                                    if !status.is_background_waiting()
                                        && !turn_id.trim().is_empty() =>
                                {
                                    if let Some(prev) = current_turn.as_ref()
                                        && prev != turn_id
                                    {
                                        ended_by_status.insert(prev.clone());
                                    }
                                    ended_by_status.remove(turn_id);
                                    if seen_turn_set.insert(turn_id.clone()) {
                                        seen_turns.push(turn_id.clone());
                                    }
                                    current_turn = Some(turn_id.clone());
                                }
                                _ => {}
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
        for tid in &ended_lifecycle_turns {
            if seen_turn_set.insert(tid.clone()) {
                seen_turns.push(tid.clone());
            }
        }
        for tid in seen_turns {
            if live_busy_turn_id.as_deref() == Some(tid.as_str()) {
                continue;
            }
            if unfinalized_turns.contains(&tid) {
                continue;
            }
            if gap_turns.contains(&tid) {
                continue;
            }
            let explicitly_ended =
                ended_by_status.contains(&tid) || ended_lifecycle_turns.contains(&tid);
            if explicitly_ended {
                out.insert(tid);
                continue;
            }
            if open_streaming_by_turn
                .get(&tid)
                .is_some_and(|s| !s.is_empty())
            {
                continue;
            }
            if open_tools_by_turn.get(&tid).is_some_and(|s| !s.is_empty()) {
                continue;
            }
            if has_finalized_assistant.contains(&tid) && live_busy_turn_id.is_none() {
                out.insert(tid);
            }
        }
        Ok(out)
    }
    /// Returns the highest `source_shim_seq` at which an authoritative foreground-settling status
    /// (`Idle`, `Closed`, or `Error`) was persisted for `(agent_id, shim_generation_id)`.
    /// Any shim-only historical `DispatchedPromptRecord` with `dispatched_after_seq < max_settled`
    /// is causally proven to predate that settlement and must never be resurrected as live
    /// `Running` during cold reattach.
    pub fn max_settled_status_shim_seq(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
    ) -> Result<u64, StoreError> {
        let sgen = shim_generation_id.trim();
        if sgen.is_empty() {
            return Ok(0);
        }
        let conn = self.read_conn()?;
        let mut max_seq: u64 = conn
            .query_row(
                "SELECT COALESCE(MAX(ended_shim_seq), 0)
                 FROM turn_lifecycle
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND state = 'ended'
                   AND end_reason IN ('idle', 'closed', 'error', 'background_waiting')
                   AND ended_shim_seq > 0",
                params![agent_id, sgen],
                |r| r.get::<_, i64>(0),
            )
            .unwrap_or(0)
            .max(0) as u64;
        let mut stmt = conn.prepare(
            "SELECT source_shim_seq, payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type = 'status_changed'
               AND source_shim_gen = ?2
               AND source_shim_seq > ?3
             ORDER BY source_shim_seq DESC",
        )?;
        let rows = stmt.query_map(params![agent_id, sgen, max_seq as i64], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
        })?;
        for row in rows {
            let (raw_seq, payload_json) = row?;
            let seq = raw_seq.max(0) as u64;
            if seq <= max_seq {
                break;
            }
            if let Ok(TimelinePayload::StatusChanged { status }) =
                serde_json::from_str::<TimelinePayload>(&payload_json)
                && (matches!(
                    status,
                    AgentStatus::Idle | AgentStatus::Closed | AgentStatus::Error { .. }
                ) || status.is_background_waiting())
            {
                max_seq = seq;
                break;
            }
        }
        Ok(max_seq)
    }
    /// Detects a previously-contaminated phantom `Running { turn_id }` state left behind by an
    /// older daemon bug where cold reattach synthesized `StatusChanged(Running { old_turn })` on
    /// top of `StatusChanged(Idle)` at the exact same `(source_shim_gen, source_shim_seq)` with
    /// zero new prompt/message/tool activity.
    ///
    /// Returns `Ok(Some((turn_id, shim_seq)))` ONLY when ALL five mathematical proof conditions
    /// hold, ensuring genuine silent long-thinking turns are NEVER misclassified as phantom.
    fn detect_phantom_resurrected_running_turn_conn(
        conn: &rusqlite::Connection,
        agent_id: &str,
        status: &AgentStatus,
        shim_generation_id: &str,
    ) -> Result<Option<(String, u64)>, StoreError> {
        let AgentStatus::Running { turn_id } = status else {
            return Ok(None);
        };
        let tid = turn_id.trim();
        let sgen = shim_generation_id.trim();
        if tid.is_empty() || sgen.is_empty() {
            return Ok(None);
        }
        // Condition 5: Must have no pending prompt dispatch for this agent/turn.
        let has_pending_dispatch: bool = conn
            .query_row(
                "SELECT 1 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1
                 LIMIT 1",
                params![agent_id],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        if has_pending_dispatch {
            return Ok(None);
        }
        // Condition 1 & 2: Inspect the last two `status_changed` rows.
        let mut stmt = conn.prepare(
            "SELECT seq, source_shim_seq, source_shim_gen, payload_json
             FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'status_changed'
             ORDER BY seq DESC
             LIMIT 2",
        )?;
        let status_rows: Vec<(i64, i64, String, String)> = stmt
            .query_map(params![agent_id], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                ))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        if status_rows.len() < 2 {
            return Ok(None);
        }
        let (run_seq, run_sseq, ref run_sgen, ref run_json) = status_rows[0];
        let (prev_seq, prev_sseq, ref prev_sgen, ref prev_json) = status_rows[1];
        if run_sseq <= 0
            || run_sseq != prev_sseq
            || run_sgen.trim() != sgen
            || prev_sgen.trim() != sgen
        {
            return Ok(None);
        }
        let latest_matches = matches!(
            serde_json::from_str::<TimelinePayload>(run_json),
            Ok(TimelinePayload::StatusChanged {
                status: AgentStatus::Running { turn_id: ref rt }
            }) if rt == tid
        );
        let prev_was_settled = matches!(
            serde_json::from_str::<TimelinePayload>(prev_json),
            Ok(TimelinePayload::StatusChanged {
                status: AgentStatus::Idle | AgentStatus::Closed | AgentStatus::Error { .. }
            })
        );
        if !latest_matches || !prev_was_settled {
            return Ok(None);
        }
        // Condition 3: `turn_id` MUST already have existed BEFORE `prev_seq` (proving it was an
        // old historical turn that had already settled by `prev_seq`, not a brand-new turn).
        let existed_before_idle: bool = conn
            .query_row(
                "SELECT 1 FROM timeline_events
                 WHERE agent_id = ?1 AND turn_id = ?2 AND seq < ?3
                 LIMIT 1",
                params![agent_id, tid, prev_seq],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        if !existed_before_idle {
            return Ok(None);
        }
        // Condition 4: No real prompt, assistant output, thinking, or tool call occurred after `prev_seq`.
        let has_real_activity_after_idle: bool = conn
            .query_row(
                "SELECT 1 FROM timeline_events
                 WHERE agent_id = ?1
                   AND seq > ?2
                   AND seq != ?3
                   AND event_type IN (
                       'user_prompt', 'agent_message', 'assistant_message',
                       'assistant_thinking', 'tool_call', 'permission_request', 'question_request'
                   )
                 LIMIT 1",
                params![agent_id, prev_seq, run_seq],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        if has_real_activity_after_idle {
            return Ok(None);
        }
        Ok(Some((tid.to_string(), run_sseq as u64)))
    }
    pub fn detect_phantom_resurrected_running_turn(
        &self,
        agent_id: &str,
        status: &AgentStatus,
        shim_generation_id: &str,
    ) -> Result<Option<(String, u64)>, StoreError> {
        let conn = self.read_conn()?;
        Self::detect_phantom_resurrected_running_turn_conn(
            &conn,
            agent_id,
            status,
            shim_generation_id,
        )
    }
    /// Atomically verifies ALL 5 phantom-resurrection proof conditions against live SQLite state
    /// and heals the session back to `Idle` inside ONE `IMMEDIATE` transaction, eliminating any
    /// TOCTOU race with concurrent genuine prompt dispatches or status transitions.
    pub fn detect_and_heal_phantom_resurrected_running_turn(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
    ) -> Result<Option<(String, u64, TimelineEvent, AgentSummary)>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let live_row: Option<(String, u32)> = tx
            .query_row(
                "SELECT status_json, timeline_epoch FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, u32>(1).unwrap_or(1))),
            )
            .optional()?;
        let Some((raw_status, epoch)) = live_row else {
            return Ok(None);
        };
        let Ok(live_status) = serde_json::from_str::<AgentStatus>(&raw_status) else {
            return Ok(None);
        };
        let Some((phantom_tid, phantom_sseq)) = Self::detect_phantom_resurrected_running_turn_conn(
            &tx,
            agent_id,
            &live_status,
            shim_generation_id,
        )?
        else {
            return Ok(None);
        };
        let (ev, _) = self.append_timeline_event_in_tx_with_shim_source(
            &tx,
            agent_id,
            epoch.max(1),
            Some(&phantom_tid),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            (phantom_sseq > 0).then_some((phantom_sseq, shim_generation_id)),
        )?;
        let now_ms = Utc::now().timestamp_millis();
        tx.execute(
            "UPDATE turn_lifecycle
             SET state = 'ended',
                 ended_at_ms = COALESCE(ended_at_ms, ?1),
                 ended_shim_seq = CASE WHEN ?2 > 0 THEN ?2 ELSE COALESCE(ended_shim_seq, 0) END,
                 end_reason = 'reconciled'
             WHERE agent_id = ?3 AND turn_id = ?4",
            params![now_ms, phantom_sseq as i64, agent_id, phantom_tid],
        )?;
        let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
        let mut ag_opt = tx
            .query_row(&sql, params![agent_id], map_agent_row)
            .optional()?;
        if let Some(ref mut ag) = ag_opt {
            ag.queued_prompts = load_queued_prompts_for_agent(&tx, &ag.agent_id)?;
            ag.foreground_started_at_ms =
                load_foreground_started_at_ms_conn(&tx, &ag.agent_id, &ag.status);
        }
        tx.commit()?;
        Ok(ag_opt.map(|ag| (phantom_tid, phantom_sseq, ev, ag)))
    }
    /// Atomically heals a proven phantom-resurrected `Running { turn_id }` session back to `Idle`,
    /// recording the transition in `timeline_events` and `turn_lifecycle` so clients converge
    /// cleanly without touching genuine in-flight turns.
    pub fn heal_phantom_running_turn_to_idle(
        &self,
        agent_id: &str,
        phantom_turn_id: &str,
        shim_generation_id: &str,
        shim_seq: u64,
    ) -> Result<Option<(TimelineEvent, AgentSummary)>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let epoch: u32 = tx
            .query_row(
                "SELECT timeline_epoch FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get::<_, u32>(0),
            )
            .optional()?
            .unwrap_or(1)
            .max(1);
        let (ev, _) = self.append_timeline_event_in_tx_with_shim_source(
            &tx,
            agent_id,
            epoch,
            Some(phantom_turn_id),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            (shim_seq > 0).then_some((shim_seq, shim_generation_id)),
        )?;
        let now_ms = Utc::now().timestamp_millis();
        tx.execute(
            "UPDATE turn_lifecycle
             SET state = 'ended',
                 ended_at_ms = COALESCE(ended_at_ms, ?1),
                 ended_shim_seq = CASE WHEN ?2 > 0 THEN ?2 ELSE COALESCE(ended_shim_seq, 0) END,
                 end_reason = 'reconciled'
             WHERE agent_id = ?3 AND turn_id = ?4",
            params![now_ms, shim_seq as i64, agent_id, phantom_turn_id],
        )?;
        let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
        let mut ag_opt = tx
            .query_row(&sql, params![agent_id], map_agent_row)
            .optional()?;
        if let Some(ref mut ag) = ag_opt {
            ag.queued_prompts = load_queued_prompts_for_agent(&tx, &ag.agent_id)?;
            ag.foreground_started_at_ms =
                load_foreground_started_at_ms_conn(&tx, &ag.agent_id, &ag.status);
        }
        tx.commit()?;
        Ok(ag_opt.map(|ag| (ev, ag)))
    }
    /// Lists open (`ended_at_ms IS NULL`) provider-internal background tasks recorded in
    /// `provider_bg_tasks`, keyed globally by `call_id` (turn-independent).
    pub fn list_open_provider_bg_tasks(
        &self,
        agent_id: &str,
    ) -> Result<Vec<(String, String)>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT call_id, kind
             FROM provider_bg_tasks
             WHERE agent_id = ?1 AND ended_at_ms IS NULL
             ORDER BY started_at_ms ASC",
        )?;
        let rows = stmt
            .query_map(params![agent_id], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }
    /// Lists already-finalized (`streaming == false`) assistant message `item_id`s for
    /// `(agent_id, turn_id)` in main `timeline_events`, so three-source reattach merging never
    /// reopens a finalized segment from an older spill snapshot (R17-04).
    pub fn list_finalized_assistant_item_ids(
        &self,
        agent_id: &str,
        turn_id: &str,
    ) -> std::collections::HashSet<String> {
        let mut out = std::collections::HashSet::new();
        if turn_id.trim().is_empty() {
            return out;
        }
        let Ok(conn) = self.read_conn() else {
            return out;
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT payload_json
             FROM timeline_events
             WHERE agent_id = ?1 AND turn_id = ?2 AND event_type = 'assistant_message'",
        ) else {
            return out;
        };
        if let Ok(rows) = stmt.query_map(params![agent_id, turn_id], |r| r.get::<_, String>(0)) {
            for payload_json in rows.flatten() {
                if let Ok(TimelinePayload::AssistantMessage {
                    item_id,
                    streaming: false,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                    && !item_id.is_empty()
                {
                    out.insert(item_id);
                }
            }
        }
        out
    }
    /// Returns the subset of `settled_turn_ids` whose terminal status (`Idle`/`Closed`/`Error`) or
    /// superseding turn start was durably persisted with `source_shim_seq <= confirmed_cursor` on
    /// the same `shim_generation_id` (R19-01).
    ///
    /// Unlike `MAX(source_shim_seq)`, this NEVER assumes earlier unconfirmed frames succeeded when
    /// `confirmed_cursor` stayed behind due to a transient write failure: any settled turn that
    /// ended strictly AFTER `confirmed_cursor` (or whose completion frame predates cursor tracking)
    /// is excluded so cold reattach replays its frames `> confirmed_cursor` idempotently and
    /// recovers any missing replies or tool calls still in the shim ring buffer.
    pub fn list_turns_settled_within_confirmed_cursor(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        confirmed_cursor: u64,
        settled_turn_ids: &std::collections::HashSet<String>,
    ) -> std::collections::HashSet<String> {
        let mut out = std::collections::HashSet::new();
        let sgen = shim_generation_id.trim();
        if sgen.is_empty() || confirmed_cursor == 0 || settled_turn_ids.is_empty() {
            return out;
        }
        let Ok(conn) = self.read_conn() else {
            return out;
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT turn_id, event_type, payload_json, source_shim_seq, source_shim_gen
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type IN ('assistant_message', 'status_changed', 'tool_call')
             ORDER BY seq ASC",
        ) else {
            return out;
        };
        let mut seen_turns: Vec<String> = Vec::new();
        let mut seen_turn_set: std::collections::HashSet<String> = std::collections::HashSet::new();
        let mut current_turn: Option<String> = None;

        if let Ok(rows) = stmt.query_map(params![agent_id], |r| {
            Ok((
                r.get::<_, Option<String>>(0)?,
                r.get::<_, Option<String>>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, String>(4)?,
            ))
        }) {
            for (tid_opt, ev_type_opt, payload_json, raw_sseq, row_sgen) in rows.flatten() {
                let within_confirmed = raw_sseq > 0
                    && (raw_sseq as u64) <= confirmed_cursor
                    && row_sgen.trim() == sgen;
                let tid = tid_opt
                    .as_deref()
                    .map(str::trim)
                    .filter(|t| !t.is_empty())
                    .map(ToOwned::to_owned);
                match ev_type_opt.as_deref() {
                    Some("assistant_message") | Some("tool_call") => {
                        if let Some(tid) = tid {
                            if seen_turn_set.insert(tid.clone()) {
                                seen_turns.push(tid.clone());
                            }
                            current_turn = Some(tid);
                        }
                    }
                    Some("status_changed") => {
                        if let Ok(TimelinePayload::StatusChanged { status }) =
                            serde_json::from_str::<TimelinePayload>(&payload_json)
                        {
                            match status {
                                AgentStatus::Idle
                                | AgentStatus::Closed
                                | AgentStatus::Error { .. } => {
                                    if within_confirmed {
                                        if let Some(prev) = current_turn.take()
                                            && settled_turn_ids.contains(&prev)
                                        {
                                            out.insert(prev);
                                        }
                                        for t in &seen_turns {
                                            if settled_turn_ids.contains(t) {
                                                out.insert(t.clone());
                                            }
                                        }
                                    } else {
                                        current_turn = None;
                                    }
                                }
                                AgentStatus::Running { turn_id: next_tid }
                                | AgentStatus::AwaitingPermission {
                                    turn_id: next_tid, ..
                                } if !next_tid.trim().is_empty() => {
                                    if within_confirmed
                                        && let Some(prev) = current_turn.as_ref()
                                        && prev != &next_tid
                                        && settled_turn_ids.contains(prev)
                                    {
                                        out.insert(prev.clone());
                                    }
                                    if seen_turn_set.insert(next_tid.clone()) {
                                        seen_turns.push(next_tid.clone());
                                    }
                                    current_turn = Some(next_tid);
                                }
                                AgentStatus::AutonomousWakeup { ref turn_id, .. }
                                    if !status.is_background_waiting()
                                        && !turn_id.trim().is_empty() =>
                                {
                                    if within_confirmed
                                        && let Some(prev) = current_turn.as_ref()
                                        && prev != turn_id
                                        && settled_turn_ids.contains(prev)
                                    {
                                        out.insert(prev.clone());
                                    }
                                    if seen_turn_set.insert(turn_id.clone()) {
                                        seen_turns.push(turn_id.clone());
                                    }
                                    current_turn = Some(turn_id.clone());
                                }
                                _ => {}
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
        out
    }
    /// Lists open (`streaming == true`) assistant message segments along with their persisted shim
    /// frame provenance `(source_shim_seq, source_shim_gen)` in chronological `seq ASC` order for
    /// `agent_id` (scoped directly to `turn_id` when known — NEVER clamped by a newer queued/steered
    /// `UserPrompt`'s `seq` — or falling back to `seq > latest_prompt_seq` when `turn_id` is `None`)
    /// so cold-reattached providers can rehydrate open segments WITHOUT double-concatenating frames
    /// that the surviving shim will replay (R14-02 / R15-02 / R18-04).
    pub fn list_open_streaming_assistant_segments_with_source(
        &self,
        agent_id: &str,
        turn_id: Option<&str>,
    ) -> Vec<StoredOpenStreamingSegment> {
        let Ok(conn) = self.read_conn() else {
            return Vec::new();
        };
        let target_tid = turn_id.map(str::trim).filter(|t| !t.is_empty());
        let latest_prompt_seq: i64 = conn
            .query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'user_prompt'",
                params![agent_id],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let mut out = Vec::new();
        if let Some(tid) = target_tid {
            let Ok(mut stmt) = conn.prepare(
                "SELECT seq, payload_json, source_shim_seq, source_shim_gen,
                        COALESCE(first_source_shim_seq, 0)
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND event_type = 'assistant_message'
                   AND (turn_id = ?2 OR (turn_id IS NULL AND seq > ?3))
                 ORDER BY seq ASC",
            ) else {
                return Vec::new();
            };
            if let Ok(rows) = stmt.query_map(params![agent_id, tid, latest_prompt_seq], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, i64>(4)?,
                ))
            }) {
                for (tl_seq, payload_json, sseq, sgen, raw_fseq) in rows.flatten() {
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                        && !item_id.is_empty()
                    {
                        let sseq_u = sseq.max(0) as u64;
                        let fseq_u = if raw_fseq > 0 {
                            raw_fseq as u64
                        } else {
                            sseq_u
                        };
                        out.push(StoredOpenStreamingSegment {
                            timeline_seq: tl_seq.max(0) as u64,
                            item_id,
                            text,
                            source_shim_seq: sseq_u,
                            source_shim_gen: sgen,
                            first_source_shim_seq: fseq_u,
                            has_explicit_first_source_shim_seq: raw_fseq > 0,
                        });
                    }
                }
            }
        } else {
            let Ok(mut stmt) = conn.prepare(
                "SELECT seq, payload_json, source_shim_seq, source_shim_gen,
                        COALESCE(first_source_shim_seq, 0)
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND event_type = 'assistant_message'
                   AND seq > ?2
                 ORDER BY seq ASC",
            ) else {
                return Vec::new();
            };
            if let Ok(rows) = stmt.query_map(params![agent_id, latest_prompt_seq], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, i64>(4)?,
                ))
            }) {
                for (tl_seq, payload_json, sseq, sgen, raw_fseq) in rows.flatten() {
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                        && !item_id.is_empty()
                    {
                        let sseq_u = sseq.max(0) as u64;
                        let fseq_u = if raw_fseq > 0 {
                            raw_fseq as u64
                        } else {
                            sseq_u
                        };
                        out.push(StoredOpenStreamingSegment {
                            timeline_seq: tl_seq.max(0) as u64,
                            item_id,
                            text,
                            source_shim_seq: sseq_u,
                            source_shim_gen: sgen,
                            first_source_shim_seq: fseq_u,
                            has_explicit_first_source_shim_seq: raw_fseq > 0,
                        });
                    }
                }
            }
        }
        out
    }
    /// Lists open (`streaming == true`) assistant message `(item_id, text)` pairs in chronological
    /// `seq ASC` order for `agent_id` (R14-02 / R15-02).
    pub fn list_open_streaming_assistant_segments(
        &self,
        agent_id: &str,
        turn_id: Option<&str>,
    ) -> Vec<(String, String)> {
        self.list_open_streaming_assistant_segments_with_source(agent_id, turn_id)
            .into_iter()
            .map(|seg| (seg.item_id, seg.text))
            .collect()
    }
    /// Lists all still-open (`streaming == true`) assistant message segments grouped by `turn_id`
    /// (excluding ambiguous legacy reconciliation items) in chronological `seq ASC` order so cold
    /// reattach recovers the exact open-segment accumulator and `item_id` for BOTH the active turn
    /// AND historical recovery turns interrupted mid-message (R21-01).
    pub fn list_open_streaming_assistant_segments_by_turn(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
    ) -> HashMap<String, Vec<StoredOpenStreamingSegment>> {
        let mut out: HashMap<String, Vec<StoredOpenStreamingSegment>> = HashMap::new();
        let Ok(conn) = self.read_conn() else {
            return out;
        };
        let ambig_ids: std::collections::HashSet<String> = conn
            .prepare("SELECT item_id FROM ambiguous_legacy_segments WHERE agent_id = ?1")
            .ok()
            .and_then(|mut s| {
                s.query_map(params![agent_id], |r| r.get::<_, String>(0))
                    .ok()
                    .map(|rows| rows.flatten().collect())
            })
            .unwrap_or_default();
        let Ok(mut stmt) = conn.prepare(
            "SELECT seq, turn_id, payload_json, source_shim_seq, source_shim_gen,
                    COALESCE(first_source_shim_seq, 0)
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type = 'assistant_message'
               AND turn_id IS NOT NULL
               AND (source_shim_gen = ?2 OR source_shim_gen = '' OR ?2 = '')
             ORDER BY seq ASC",
        ) else {
            return out;
        };
        if let Ok(rows) = stmt.query_map(params![agent_id, shim_generation_id], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, i64>(5)?,
            ))
        }) {
            for (tl_seq, tid, payload_json, sseq, sgen, raw_fseq) in rows.flatten() {
                if tid.is_empty() {
                    continue;
                }
                if let Ok(TimelinePayload::AssistantMessage {
                    item_id,
                    text,
                    streaming: true,
                }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                    && !item_id.is_empty()
                    && !item_id.ends_with("__reconcile_replay")
                    && !ambig_ids.contains(&item_id)
                {
                    let sseq_u = sseq.max(0) as u64;
                    let fseq_u = if raw_fseq > 0 {
                        raw_fseq as u64
                    } else {
                        sseq_u
                    };
                    let seg = StoredOpenStreamingSegment {
                        timeline_seq: tl_seq.max(0) as u64,
                        item_id: item_id.clone(),
                        text,
                        source_shim_seq: sseq_u,
                        source_shim_gen: sgen,
                        first_source_shim_seq: fseq_u,
                        has_explicit_first_source_shim_seq: raw_fseq > 0,
                    };
                    let list = out.entry(tid).or_default();
                    if let Some(existing) = list.iter_mut().find(|s| s.item_id == item_id) {
                        *existing = seg;
                    } else {
                        list.push(seg);
                    }
                }
            }
        }
        out
    }
    /// Atomically finalizes any lingering `streaming == true` assistant message rows for
    /// `agent_id` into `streaming == false` (scoped directly to `active_turn_id` when `Some` so a
    /// subsequent busy `UserPrompt` NEVER masks an active turn's open streaming row, or falling
    /// back to `seq > latest_prompt_seq` when `active_turn_id` is `None`), also backfilling
    /// missing `turn_id` when `NULL` (R14-02 / R15-02).
    pub fn finalize_open_streaming_assistant_messages(
        &self,
        agent_id: &str,
        active_turn_id: Option<&str>,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let latest_prompt: Option<(i64, Option<String>)> = tx
            .query_row(
                "SELECT seq, turn_id FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'user_prompt'
                 ORDER BY seq DESC
                 LIMIT 1",
                params![agent_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let (latest_prompt_seq, latest_prompt_tid) = latest_prompt.unwrap_or((0, None));
        let target_tid = active_turn_id.map(str::trim).filter(|s| !s.is_empty());
        let fallback_tid = target_tid
            .map(ToOwned::to_owned)
            .or_else(|| latest_prompt_tid.filter(|s| !s.is_empty()));

        let open_rows: Vec<(i64, u32, Option<String>, String, String, String)> = {
            let mut rows_out = Vec::new();
            if let Some(tid) = target_tid {
                let mut stmt = tx.prepare(
                    "SELECT seq, epoch, turn_id, timestamp, payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'assistant_message'
                       AND (turn_id = ?2 OR (turn_id IS NULL AND seq > ?3))
                     ORDER BY seq ASC",
                )?;
                let mapped = stmt.query_map(params![agent_id, tid, latest_prompt_seq], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)? as u32,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                })?;
                for row in mapped {
                    let (seq, epoch, row_tid, ts_str, payload_json) = row?;
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                    {
                        rows_out.push((seq, epoch, row_tid, ts_str, item_id, text));
                    }
                }
            } else {
                let mut stmt = tx.prepare(
                    "SELECT seq, epoch, turn_id, timestamp, payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'assistant_message'
                       AND seq > ?2
                     ORDER BY seq ASC",
                )?;
                let mapped = stmt.query_map(params![agent_id, latest_prompt_seq], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)? as u32,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                })?;
                for row in mapped {
                    let (seq, epoch, row_tid, ts_str, payload_json) = row?;
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                    {
                        rows_out.push((seq, epoch, row_tid, ts_str, item_id, text));
                    }
                }
            }
            rows_out
        };

        if open_rows.is_empty() {
            return Ok(Vec::new());
        }
        let ambig_ids: std::collections::HashSet<String> = tx
            .prepare("SELECT item_id FROM ambiguous_legacy_segments WHERE agent_id = ?1")
            .ok()
            .and_then(|mut s| {
                s.query_map(params![agent_id], |r| r.get::<_, String>(0))
                    .ok()
                    .map(|rows| rows.flatten().collect())
            })
            .unwrap_or_default();
        let gap_turn_ids: std::collections::HashSet<String> = tx
            .prepare("SELECT DISTINCT turn_id FROM unrecovered_turn_frame_gaps WHERE agent_id = ?1")
            .ok()
            .and_then(|mut s| {
                s.query_map(params![agent_id], |r| r.get::<_, String>(0))
                    .ok()
                    .map(|rows| rows.flatten().collect())
            })
            .unwrap_or_default();

        let mut finalized = Vec::with_capacity(open_rows.len());
        for (seq, epoch, row_tid, ts_str, item_id, text) in open_rows {
            // R21-05: Never silently finalize a preserved ring-evicted ambiguous legacy segment or
            // its isolated post-cursor reconciliation replay into a false single final answer.
            if !item_id.is_empty()
                && (ambig_ids.contains(&item_id) || item_id.ends_with("__reconcile_replay"))
            {
                continue;
            }
            let eff_tid = row_tid
                .filter(|s| !s.is_empty())
                .or_else(|| fallback_tid.clone());
            // R28-02: Never finalize an assistant message whose turn has a persisted unrecovered
            // frame gap in `unrecovered_turn_frame_gaps` — survives unlimited restarts & new turns!
            if eff_tid
                .as_deref()
                .is_some_and(|tid| gap_turn_ids.contains(tid))
            {
                continue;
            }
            let final_payload = TimelinePayload::AssistantMessage {
                item_id: item_id.clone(),
                text,
                streaming: false,
            };
            if item_id.is_empty() {
                let payload_json = serde_json::to_string(&final_payload)?;
                tx.execute(
                    "UPDATE timeline_events
                     SET payload_json = ?1, turn_id = COALESCE(turn_id, ?2)
                     WHERE seq = ?3",
                    params![payload_json, eff_tid.as_deref(), seq],
                )?;
                finalized.push(TimelineEvent {
                    seq: seq as u64,
                    epoch,
                    agent_id: agent_id.to_string(),
                    turn_id: eff_tid,
                    timestamp: parse_ts(&ts_str),
                    payload: final_payload,
                });
            } else {
                let (saved_ev, mutated) = self.append_timeline_event_in_tx(
                    &tx,
                    agent_id,
                    epoch,
                    eff_tid.as_deref(),
                    final_payload,
                )?;
                if mutated {
                    finalized.push(saved_ev);
                }
            }
        }
        tx.commit()?;
        Ok(finalized)
    }
    /// Find the highest numeric segment suffix (`_N`) already persisted for an active turn across
    /// all shim-backed providers (`agy_msg_`, `pi_msg_`, `acp_msg_`, `{slug}_msg_`, and `_th_`) so a
    /// reattached driver continues segment numbering cleanly without ID collisions.
    pub fn max_turn_segment_step(&self, agent_id: &str, turn_id: &str) -> u64 {
        let Ok(conn) = self.read_conn() else {
            return 0;
        };
        let pattern_msg = format!("item_id:%_msg_{turn_id}_%");
        let pattern_th = format!("item_id:%_th_{turn_id}_%");
        let msg_marker = format!("_msg_{turn_id}_");
        let th_marker = format!("_th_{turn_id}_");
        let Ok(mut stmt) = conn.prepare(
            "SELECT coalesce_key FROM timeline_events
             WHERE agent_id = ?1 AND (coalesce_key LIKE ?2 OR coalesce_key LIKE ?3)",
        ) else {
            return 0;
        };
        let mut max_step = 0u64;
        if let Ok(rows) = stmt.query_map(params![agent_id, pattern_msg, pattern_th], |r| {
            r.get::<_, String>(0)
        }) {
            for key in rows.flatten() {
                let Some(rest) = key.strip_prefix("item_id:") else {
                    continue;
                };
                let suffix = rest
                    .find(&msg_marker)
                    .filter(|&i| i > 0)
                    .map(|i| &rest[i + msg_marker.len()..])
                    .or_else(|| {
                        rest.find(&th_marker)
                            .filter(|&i| i > 0)
                            .map(|i| &rest[i + th_marker.len()..])
                    });
                if let Some(s) = suffix
                    && let Ok(n) = s.parse::<u64>()
                {
                    max_step = max_step.max(n);
                }
            }
        }
        max_step
    }
    /// Returns the highest persisted stream segment suffix (`_N`) per `turn_id` whose events are
    /// ALREADY confirmed at or before `confirmed_cursor` in `shim_generation_id` (R20-02).
    ///
    /// Strictly excludes unconfirmed same-generation rows with `source_shim_seq > confirmed_cursor`
    /// (so replaying an unconfirmed segment under `R19-01b` still allocates its original `_N` and
    /// deduplicates in place), while preserving confirmed pre-tool segments (`<= confirmed_cursor`,
    /// e.g. `R20-02` `_1` before tool call -> post-tool frame allocates `_2`).
    pub fn list_max_turn_segment_steps_through_cursor(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        confirmed_cursor: u64,
    ) -> HashMap<String, u64> {
        let mut out: HashMap<String, u64> = HashMap::new();
        let Ok(conn) = self.read_conn() else {
            return out;
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT turn_id, coalesce_key
             FROM timeline_events
             WHERE agent_id = ?1
               AND turn_id IS NOT NULL
               AND (coalesce_key LIKE 'item_id:%_msg_%' OR coalesce_key LIKE 'item_id:%_th_%')
               AND (
                    (
                        (CASE WHEN first_source_shim_seq > 0 THEN first_source_shim_seq ELSE source_shim_seq END) > 0
                        AND (CASE WHEN first_source_shim_seq > 0 THEN first_source_shim_seq ELSE source_shim_seq END) <= ?2
                        AND (source_shim_gen = ?3 OR source_shim_gen = '' OR ?3 = '')
                    )
                    OR (source_shim_seq = 0 AND ?2 > 0)
               )",
        ) else {
            return out;
        };
        if let Ok(rows) = stmt.query_map(
            params![agent_id, confirmed_cursor as i64, shim_generation_id],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        ) {
            for (tid, key) in rows.flatten() {
                if tid.is_empty() {
                    continue;
                }
                let Some(rest) = key.strip_prefix("item_id:") else {
                    continue;
                };
                let msg_marker = format!("_msg_{tid}_");
                let th_marker = format!("_th_{tid}_");
                let suffix = rest
                    .find(&msg_marker)
                    .filter(|&i| i > 0)
                    .map(|i| &rest[i + msg_marker.len()..])
                    .or_else(|| {
                        rest.find(&th_marker)
                            .filter(|&i| i > 0)
                            .map(|i| &rest[i + th_marker.len()..])
                    });
                if let Some(s) = suffix
                    && let Ok(n) = s.parse::<u64>()
                {
                    let entry = out.entry(tid).or_insert(0);
                    *entry = (*entry).max(n);
                }
            }
        }
        out
    }
    /// Returns `true` when `timeline_events` already contains a confirmed same-generation event
    /// (`0 < source_shim_seq <= confirmed_cursor`) strictly AFTER the latest open streaming row
    /// for `item_id` (R20-05). Proves a legacy unsequenced open segment predates `confirmed_cursor`
    /// even when its originating shim frame was evicted from the ring buffer.
    pub fn has_confirmed_event_after_open_segment(
        &self,
        agent_id: &str,
        item_id: &str,
        shim_generation_id: &str,
        confirmed_cursor: u64,
    ) -> bool {
        if confirmed_cursor == 0 || item_id.is_empty() {
            return false;
        }
        let Ok(conn) = self.read_conn() else {
            return false;
        };
        let ckey = format!("item_id:{item_id}");
        let seg_seq: Option<i64> = conn
            .query_row(
                "SELECT seq FROM timeline_events
                 WHERE agent_id = ?1 AND coalesce_key = ?2
                 ORDER BY seq DESC LIMIT 1",
                params![agent_id, ckey],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten();
        let Some(seg_seq) = seg_seq else {
            return false;
        };
        conn.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM timeline_events
                WHERE agent_id = ?1
                  AND seq > ?2
                  AND source_shim_seq > 0
                  AND source_shim_seq <= ?3
                  AND (source_shim_gen = ?4 OR source_shim_gen = '' OR ?4 = '')
             )",
            params![
                agent_id,
                seg_seq,
                confirmed_cursor as i64,
                shim_generation_id
            ],
            |r| r.get::<_, i64>(0),
        )
        .unwrap_or(0)
            != 0
    }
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
    /// Durably flags an unsequenced legacy open segment whose ring-evicted history cannot be
    /// proven confirmed vs. unconfirmed so reconciliation stays explicit across restarts (R21-05).
    pub fn record_ambiguous_legacy_segment(
        &self,
        agent_id: &str,
        item_id: &str,
        turn_id: Option<&str>,
        confirmed_cursor: u64,
        earliest_buffered_seq: u64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let now_str = Utc::now().to_rfc3339();
        conn.execute(
            "INSERT INTO ambiguous_legacy_segments
                (agent_id, item_id, turn_id, confirmed_cursor, earliest_buffered_seq, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(agent_id, item_id) DO UPDATE SET
                turn_id = COALESCE(excluded.turn_id, ambiguous_legacy_segments.turn_id),
                confirmed_cursor = excluded.confirmed_cursor,
                earliest_buffered_seq = excluded.earliest_buffered_seq",
            params![
                agent_id,
                item_id,
                turn_id,
                confirmed_cursor as i64,
                earliest_buffered_seq as i64,
                now_str,
            ],
        )?;
        Ok(())
    }
    /// Lists all `item_id`s currently flagged for explicit ring-evicted legacy reconciliation
    /// for `agent_id` (R21-05).
    pub fn list_ambiguous_legacy_segments(
        &self,
        agent_id: &str,
    ) -> std::collections::HashSet<String> {
        let Ok(conn) = self.read_conn() else {
            return std::collections::HashSet::new();
        };
        conn.prepare("SELECT item_id FROM ambiguous_legacy_segments WHERE agent_id = ?1")
            .ok()
            .and_then(|mut s| {
                s.query_map(params![agent_id], |r| r.get::<_, String>(0))
                    .ok()
                    .map(|rows| rows.flatten().collect())
            })
            .unwrap_or_default()
    }
    /// Returns `true` when `timeline_events` already carries a reconciliation warning notice for
    /// `item_id` on `agent_id` so repeated cold restarts never duplicate notices (R21-05).
    pub fn has_legacy_reconcile_notice(&self, agent_id: &str, item_id: &str) -> bool {
        let Ok(conn) = self.read_conn() else {
            return false;
        };
        Self::has_legacy_reconcile_notice_in_conn(&conn, agent_id, item_id)
    }
    fn has_legacy_reconcile_notice_in_conn(
        conn: &rusqlite::Connection,
        agent_id: &str,
        item_id: &str,
    ) -> bool {
        let marker = "[reattach_legacy_reconcile_required]";
        let needle = format!("`{item_id}`");
        let Ok(mut stmt) = conn.prepare(
            "SELECT payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'notice'",
        ) else {
            return false;
        };
        stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
            .ok()
            .into_iter()
            .flatten()
            .flatten()
            .any(|raw| raw.contains(marker) && raw.contains(&needle))
    }
    fn legacy_reconcile_notice_message(
        item_id: &str,
        confirmed_cursor: u64,
        earliest_buffered_seq: u64,
    ) -> String {
        format!(
            "[reattach_legacy_reconcile_required] Unsequenced legacy open segment `{item_id}` cannot be deterministically reconciled against ring-evicted history (confirmed_cursor={confirmed_cursor}, earliest_buffered_seq={earliest_buffered_seq}); preserving legacy prefix and isolating post-cursor replay `{item_id}__reconcile_replay` for explicit reconciliation."
        )
    }
    /// Atomically commits all three persistence steps for an unverifiable ring-evicted legacy
    /// open segment inside ONE SQLite transaction (R21-05 / R22-06):
    /// 1. Upserts `ambiguous_legacy_segments`;
    /// 2. Preserves the original open legacy `AssistantMessage { streaming: true }` row;
    /// 3. Inserts the `[reattach_legacy_reconcile_required]` warning `Notice` if absent.
    ///
    /// Any failure (including a failed Notice INSERT) rolls back the entire transaction cleanly
    /// so no half-committed ambiguity flag can ever suppress future Notice emission.
    pub fn commit_ambiguous_legacy_segment_atomic(
        &self,
        agent_id: &str,
        item_id: &str,
        turn_id: Option<&str>,
        legacy_text: &str,
        confirmed_cursor: u64,
        earliest_buffered_seq: u64,
    ) -> Result<(Option<TimelineEvent>, Option<TimelineEvent>), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO ambiguous_legacy_segments
                (agent_id, item_id, turn_id, confirmed_cursor, earliest_buffered_seq, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(agent_id, item_id) DO UPDATE SET
                turn_id = COALESCE(excluded.turn_id, ambiguous_legacy_segments.turn_id),
                confirmed_cursor = excluded.confirmed_cursor,
                earliest_buffered_seq = excluded.earliest_buffered_seq",
            params![
                agent_id,
                item_id,
                turn_id,
                confirmed_cursor as i64,
                earliest_buffered_seq as i64,
                now_str,
            ],
        )?;
        let preserved_ev = if !legacy_text.is_empty() {
            let (ev, mutated) = self.append_timeline_event_in_tx_with_shim_source(
                &tx,
                agent_id,
                1,
                turn_id,
                TimelinePayload::AssistantMessage {
                    item_id: item_id.to_string(),
                    text: legacy_text.to_string(),
                    streaming: true,
                },
                None,
            )?;
            mutated.then_some(ev)
        } else {
            None
        };
        let notice_ev = if !Self::has_legacy_reconcile_notice_in_conn(&tx, agent_id, item_id) {
            let (ev, mutated) = self.append_timeline_event_in_tx(
                &tx,
                agent_id,
                1,
                turn_id,
                TimelinePayload::Notice {
                    level: "warning".into(),
                    message: Self::legacy_reconcile_notice_message(
                        item_id,
                        confirmed_cursor,
                        earliest_buffered_seq,
                    ),
                },
            )?;
            mutated.then_some(ev)
        } else {
            None
        };
        tx.commit()?;
        Ok((preserved_ev, notice_ev))
    }
    /// Idempotent self-healing check for pre-existing `ambiguous_legacy_segments` rows on
    /// `agent_id` (R22-06): atomically backfills any missing `[reattach_legacy_reconcile_required]`
    /// warning `Notice` (at most 1 per flagged `item_id`) and strictly propagates SQLite errors.
    pub fn ensure_ambiguous_legacy_reconcile_notices(
        &self,
        agent_id: &str,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let flagged: Vec<(String, Option<String>, u64, u64)> = {
            let mut stmt = tx.prepare(
                "SELECT item_id, turn_id, confirmed_cursor, earliest_buffered_seq
                 FROM ambiguous_legacy_segments
                 WHERE agent_id = ?1
                 ORDER BY created_at ASC, item_id ASC",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Option<String>>(1)?,
                    r.get::<_, i64>(2)?.max(0) as u64,
                    r.get::<_, i64>(3)?.max(0) as u64,
                ))
            })?;
            let mut out = Vec::new();
            for row in rows {
                out.push(row?);
            }
            out
        };
        let mut emitted = Vec::new();
        for (item_id, turn_id, confirmed_cursor, earliest_buffered_seq) in flagged {
            if !Self::has_legacy_reconcile_notice_in_conn(&tx, agent_id, &item_id) {
                let (ev, mutated) = self.append_timeline_event_in_tx(
                    &tx,
                    agent_id,
                    1,
                    turn_id.as_deref(),
                    TimelinePayload::Notice {
                        level: "warning".into(),
                        message: Self::legacy_reconcile_notice_message(
                            &item_id,
                            confirmed_cursor,
                            earliest_buffered_seq,
                        ),
                    },
                )?;
                if mutated {
                    emitted.push(ev);
                }
            }
        }
        tx.commit()?;
        Ok(emitted)
    }
}
