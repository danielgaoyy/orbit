//! Persisted shim frame gaps, evidence metadata, and atomic turn rebuilds.

use chrono::Utc;
use orbit_protocol::{TimelineEvent, TimelinePayload};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::{OrbitStore, StoreError, coalesce_key, parse_ts, payload_event_type, search};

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

impl OrbitStore {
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
    fn record_turn_frame_gap_in_conn(
        conn: &Connection,
        gap: &StoredTurnFrameGap,
        created_at: &str,
    ) -> Result<bool, StoreError> {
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
                created_at,
            ],
        )?;
        if inserted == 0 {
            Self::enrich_existing_gap_metadata_in_conn(conn, gap)?;
        }
        Ok(inserted > 0)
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        Self::record_turn_frame_gap_in_conn(&conn, gap, &Utc::now().to_rfc3339())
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
            if Self::record_turn_frame_gap_in_conn(&tx, gap, &now_str)? {
                newly_inserted.push(gap.clone());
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
}
