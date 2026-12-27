//! Uncertain prompt tracking, pending attribution journals/spills, and O(k) ring/journal merging.

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::AtomicU64;

use serde::{Deserialize, Serialize};
use tokio::sync::mpsc;

use super::types::{DriverEvent, RequiredFrameDigestCheck, SessionLaunchConfig};

/// Pre-write `(message_id, turn_id, provider_rpc_id)` binding retained when
/// `write_prompt_to_shim` returns `ShimError::WriteAckTimedOut` (uncertain / `InFlight`), so
/// late peer responses (whether arriving BEFORE or AFTER a same-ID retry) restore the exact
/// original turn instead of misattributing chunks to the previous turn (R23-01).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UncertainPromptDispatch {
    pub turn_id: String,
    pub message_id: Option<String>,
    pub prompt: String,
    pub message_ids: Vec<String>,
    pub rpc_key: Option<String>,
    pub rpc_u64: Option<u64>,
    pub is_mid_turn_inject: bool,
    pub codex_next_had_plan_collab: bool,
}

/// Bounded FIFO tracker of in-flight timed-out prompt writes per live driver session (R23-01 /
/// R25-01 / R25-02).
#[derive(Debug, Default, Clone)]
pub struct UncertainPromptTracker {
    entries: std::collections::VecDeque<UncertainPromptDispatch>,
    /// Authoritative `dispatched_after_seq` boundary already confirmed for an uncertain prompt
    /// whose delivery was verified (e.g. via `ConfirmUncertainPrompt`) while the driver had not
    /// yet consumed frames through `dispatched_after_seq` (R25-02). Keyed by `turn_id`.
    confirmed_after_seq: HashMap<String, u64>,
}

impl UncertainPromptTracker {
    const MAX_ENTRIES: usize = 64;

    pub fn record(&mut self, entry: UncertainPromptDispatch) {
        if let Some(ref mid) = entry.message_id {
            self.entries.retain(|e| {
                let drop_it = e.message_id.as_deref() == Some(mid.as_str());
                if drop_it {
                    self.confirmed_after_seq.remove(&e.turn_id);
                }
                !drop_it
            });
        }
        if self.entries.len() >= Self::MAX_ENTRIES
            && let Some(evicted) = self.entries.pop_front()
        {
            self.confirmed_after_seq.remove(&evicted.turn_id);
        }
        self.entries.push_back(entry);
    }

    pub fn push(&mut self, entry: UncertainPromptDispatch) {
        self.record(entry);
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn snapshot_entries(&self) -> Vec<UncertainPromptDispatch> {
        self.entries.iter().cloned().collect()
    }

    pub fn clear(&mut self) {
        self.entries.clear();
        self.confirmed_after_seq.clear();
    }

    pub fn take_by_message_id(&mut self, message_id: &str) -> Option<UncertainPromptDispatch> {
        let mid = message_id.trim();
        if mid.is_empty() {
            return None;
        }
        let pos = self
            .entries
            .iter()
            .position(|e| e.message_id.as_deref() == Some(mid))?;
        let removed = self.entries.remove(pos)?;
        self.confirmed_after_seq.remove(&removed.turn_id);
        Some(removed)
    }

    pub fn peek_by_turn_or_message_id(
        &self,
        turn_id: &str,
        message_id: &str,
    ) -> Option<&UncertainPromptDispatch> {
        let mid = message_id.trim();
        if !mid.is_empty()
            && let Some(found) = self
                .entries
                .iter()
                .find(|e| e.message_id.as_deref() == Some(mid))
        {
            return Some(found);
        }
        let tid = turn_id.trim();
        if tid.is_empty() {
            return None;
        }
        self.entries.iter().find(|e| e.turn_id == tid)
    }

    pub fn take_by_turn_or_message_id(
        &mut self,
        turn_id: &str,
        message_id: &str,
    ) -> Option<UncertainPromptDispatch> {
        if let Some(found) = self.take_by_message_id(message_id) {
            return Some(found);
        }
        let tid = turn_id.trim();
        if tid.is_empty() {
            return None;
        }
        let pos = self.entries.iter().position(|e| e.turn_id == tid)?;
        let removed = self.entries.remove(pos)?;
        self.confirmed_after_seq.remove(&removed.turn_id);
        Some(removed)
    }

    pub fn take_by_rpc_key(&mut self, rpc_key: &str) -> Option<UncertainPromptDispatch> {
        let pos = self
            .entries
            .iter()
            .position(|e| e.rpc_key.as_deref() == Some(rpc_key))?;
        let removed = self.entries.remove(pos)?;
        self.confirmed_after_seq.remove(&removed.turn_id);
        Some(removed)
    }

    pub fn contains_rpc_key(&self, rpc_key: &str) -> bool {
        self.entries
            .iter()
            .any(|e| e.rpc_key.as_deref() == Some(rpc_key))
    }

    pub fn take_by_rpc_u64(&mut self, rpc_id: u64) -> Option<UncertainPromptDispatch> {
        let pos = self
            .entries
            .iter()
            .position(|e| e.rpc_u64 == Some(rpc_id))?;
        let removed = self.entries.remove(pos)?;
        self.confirmed_after_seq.remove(&removed.turn_id);
        Some(removed)
    }

    pub fn contains_rpc_u64(&self, rpc_id: u64) -> bool {
        self.entries.iter().any(|e| e.rpc_u64 == Some(rpc_id))
    }

    pub fn take_front_new_turn(&mut self) -> Option<UncertainPromptDispatch> {
        let pos = self.entries.iter().position(|e| !e.is_mid_turn_inject)?;
        let removed = self.entries.remove(pos)?;
        self.confirmed_after_seq.remove(&removed.turn_id);
        Some(removed)
    }

    pub fn peek_front_new_turn(&self) -> Option<&UncertainPromptDispatch> {
        self.entries.iter().find(|e| !e.is_mid_turn_inject)
    }

    pub fn has_new_turn(&self) -> bool {
        self.entries.iter().any(|e| !e.is_mid_turn_inject)
    }

    pub fn contains_message_id(&self, message_id: Option<&str>) -> bool {
        let Some(mid) = message_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return false;
        };
        self.entries
            .iter()
            .any(|e| e.message_id.as_deref() == Some(mid))
    }

    pub fn mark_confirmed_delivered(
        &mut self,
        turn_id: &str,
        message_id: &str,
        dispatched_after_seq: u64,
    ) -> bool {
        let Some(entry_tid) = self
            .peek_by_turn_or_message_id(turn_id, message_id)
            .map(|u| u.turn_id.clone())
        else {
            return false;
        };
        self.confirmed_after_seq
            .insert(entry_tid, dispatched_after_seq);
        true
    }

    pub fn confirmed_after_seq_for(&self, turn_id: &str) -> Option<u64> {
        self.confirmed_after_seq.get(turn_id).copied()
    }

    pub fn front_confirmed_after_seq(&self) -> Option<u64> {
        self.peek_front_new_turn()
            .and_then(|u| self.confirmed_after_seq.get(&u.turn_id).copied())
    }

    /// Evaluates whether a stdout frame at `frame_seq` WITHOUT an explicit provider RPC ID is
    /// causally permitted to promote the front uncertain prompt given the surviving shim's
    /// authoritative [`UncertainPromptLedgerState`] (R24-02 / R25-01 / R25-03):
    /// - `Failed(_)`: purges the confirmed-unsent prompt and returns `AttributeToPriorTurn`.
    /// - `InFlight`: keeps the uncertain prompt intact and returns `AttributeToPriorTurn`.
    /// - `Unknown`: fail-closed `DeferAttribution` so callers hold the frame in
    ///   [`PendingAttributionBuffer`] WITHOUT mutating prior turn A or advancing SQLite cursor!
    /// - `Delivered { dispatched_after_seq }`:
    ///   - If `frame_seq <= dispatched_after_seq`, the frame causally preceded D's physical write
    ///     to `child_stdin` -> `AttributeToPriorTurn`.
    ///   - Strictly when `frame_seq > dispatched_after_seq` (or unsequenced), pops and returns
    ///     `Promote(u)`.
    pub fn try_resolve_front_new_turn_for_frame(
        &mut self,
        ledger_state: &UncertainPromptLedgerState,
        frame_seq: Option<u64>,
    ) -> UncertainFrameResolution {
        match ledger_state {
            UncertainPromptLedgerState::Failed(_) => {
                let _ = self.take_front_new_turn();
                UncertainFrameResolution::AttributeToPriorTurn
            }
            UncertainPromptLedgerState::InFlight => UncertainFrameResolution::AttributeToPriorTurn,
            UncertainPromptLedgerState::Unknown => UncertainFrameResolution::DeferAttribution,
            UncertainPromptLedgerState::Delivered {
                dispatched_after_seq,
            } => {
                if let (Some(fseq), Some(dseq)) = (frame_seq, *dispatched_after_seq)
                    && fseq <= dseq
                {
                    return UncertainFrameResolution::AttributeToPriorTurn;
                }
                match self.take_front_new_turn() {
                    Some(u) => UncertainFrameResolution::Promote(u),
                    None => UncertainFrameResolution::AttributeToPriorTurn,
                }
            }
        }
    }
}

/// Three-way frame attribution decision for stdout frames without an explicit provider RPC ID
/// arriving while [`UncertainPromptTracker`] holds an unresolved prompt (R24-02 / R25-01).
#[derive(Debug, Clone)]
pub enum UncertainFrameResolution {
    /// Confirmed `InFlight`, `Failed` (purged), or `Delivered` with `frame_seq <= dispatched_after_seq`:
    /// attribute frame strictly to the prior turn without activating the uncertain prompt.
    AttributeToPriorTurn,
    /// Confirmed `Delivered` with `frame_seq > dispatched_after_seq`: promote this uncertain
    /// prompt into the active turn and attribute the frame to it.
    Promote(UncertainPromptDispatch),
    /// Ledger status is `Unknown` (temporarily unqueryable): fail-closed hold this frame in
    /// [`PendingAttributionBuffer`] without modifying prior turn A or advancing `shim_cursor`!
    DeferAttribution,
}

static ATTRIBUTION_SPILL_SEQ: AtomicU64 = AtomicU64::new(1);

/// Configuration for deterministic cross-process pending attribution journaling keyed by
/// `(agent_id, shim_generation_id)` (R27-01 / R27-03).
#[derive(Debug, Clone)]
pub struct AttributionJournalConfig {
    pub dir: PathBuf,
    pub prefix: String,
    pub agent_id: String,
    pub shim_generation_id: String,
    pub shim_instance_id: Option<String>,
    pub exit_ledger_path: Option<String>,
}

/// Current supported format version for deterministic pending attribution journal files (`R28-04`).
pub const ATTRIBUTION_JOURNAL_VERSION: u32 = 1;

/// Header line persisted at line 1 of every deterministic pending attribution journal file
/// (R27-01 / R27-03 / R28-04).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AttributionJournalHeader {
    pub version: u32,
    pub agent_id: String,
    pub shim_generation_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shim_instance_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_ledger_path: Option<String>,
}

/// Metadata written on clean child exit / EOF while attribution is still `Unknown` so post-exit
/// recovery preserves original RPC identity, prompt bindings, and sequence bounds (R27-03).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PreservedExitMetadata {
    #[serde(default)]
    pub exit_code: Option<i32>,
    #[serde(default)]
    pub uncertain_prompts: Vec<UncertainPromptDispatch>,
    #[serde(default)]
    pub oldest_seq: Option<u64>,
    #[serde(default)]
    pub latest_seq: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AttributionJournalLine {
    Header(AttributionJournalHeader),
    Frame { frame: orbit_shim::ShimFrame },
    ExitPreserved(PreservedExitMetadata),
}

/// Lightweight streaming inspection summary of a persisted attribution journal on disk (O(1) RAM;
/// R27-01 / R27-03 / R28-01 / R28-04).
#[derive(Debug, Clone)]
pub struct InspectedAttributionJournal {
    pub path: PathBuf,
    pub header: AttributionJournalHeader,
    pub min_seq: Option<u64>,
    pub max_seq: Option<u64>,
    pub frame_count: usize,
    pub contiguous_from_min: bool,
    /// Compact sorted merged closed intervals `[lo, hi]` covered by valid frames in this journal.
    pub covered_intervals: Vec<(u64, u64)>,
    /// True if this journal contains conflicting duplicate frames or non-monotonic sequence numbers.
    pub has_conflict: bool,
    pub conflict_seq: Option<u64>,
    /// SHA-256 hex digest(s) of conflicting duplicate frames observed at `conflict_seq` (`R30-01`).
    pub conflict_digests: Vec<String>,
    pub exit_preserved: Option<PreservedExitMetadata>,
}

/// Sorts and merges overlapping or adjacent closed sequence intervals `[lo, hi]` in place (`R28-01`).
pub fn merge_seq_intervals(intervals: &mut Vec<(u64, u64)>) {
    intervals.retain(|(lo, hi)| lo <= hi);
    if intervals.len() <= 1 {
        return;
    }
    intervals.sort_unstable_by_key(|&(lo, hi)| (lo, hi));
    let mut write = 0usize;
    for read in 1..intervals.len() {
        let (lo, hi) = intervals[read];
        if lo <= intervals[write].1.saturating_add(1) {
            intervals[write].1 = intervals[write].1.max(hi);
        } else {
            write += 1;
            intervals[write] = (lo, hi);
        }
    }
    intervals.truncate(write + 1);
}

/// Computes all uncovered closed sub-intervals inside `[from_seq, to_seq]` given a (possibly
/// unsorted/unmerged) slice of covered intervals (`R28-01` / `R28-02`).
pub fn compute_missing_seq_intervals(
    from_seq: u64,
    to_seq: u64,
    covered: &[(u64, u64)],
) -> Vec<(u64, u64)> {
    if from_seq > to_seq {
        return Vec::new();
    }
    let mut merged: Vec<(u64, u64)> = covered
        .iter()
        .copied()
        .filter(|&(lo, hi)| lo <= hi && hi >= from_seq && lo <= to_seq)
        .map(|(lo, hi)| (lo.max(from_seq), hi.min(to_seq)))
        .collect();
    merge_seq_intervals(&mut merged);
    let mut missing = Vec::new();
    let mut cursor = from_seq;
    for (lo, hi) in merged {
        if lo > cursor {
            missing.push((cursor, lo.saturating_sub(1)));
        }
        if hi == u64::MAX {
            return missing;
        }
        cursor = cursor.max(hi.saturating_add(1));
        if cursor > to_seq {
            break;
        }
    }
    if cursor <= to_seq {
        missing.push((cursor, to_seq));
    }
    missing
}

/// Returns `true` iff `seq` falls inside any interval in `intervals`.
pub fn seq_intervals_contain(intervals: &[(u64, u64)], seq: u64) -> bool {
    intervals.iter().any(|&(lo, hi)| seq >= lo && seq <= hi)
}

pub fn push_seq_to_intervals(intervals: &mut Vec<(u64, u64)>, seq: u64) {
    if let Some(last) = intervals.last_mut()
        && seq >= last.0
        && seq <= last.1.saturating_add(1)
    {
        last.1 = last.1.max(seq);
        return;
    }
    intervals.push((seq, seq));
    if intervals.len() > 4 {
        merge_seq_intervals(intervals);
    }
}

pub fn shim_frame_sha256(frame: &orbit_shim::ShimFrame) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    match serde_json::to_vec(frame) {
        Ok(bytes) => hasher.update(&bytes),
        Err(_) => hasher.update(format!("{frame:?}").as_bytes()),
    }
    let digest = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

pub fn sha256_hex(digest: &[u8; 32]) -> String {
    let mut s = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut s, "{b:02x}");
    }
    s
}

/// Structured integrity/conflict error returned by [`AttributionJournalKWayStream`],
/// [`validate_attribution_journals_streaming_with_ring`], and [`ReattachJournalRingMerger`]
/// (`R29-01` / `R29-03` / `R29-05`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReattachMergeError {
    /// Two sources (persisted attribution journal vs live shim ring, or two journal entries)
    /// disagreed on the exact frame contents at `conflict_seq`.
    Conflict {
        conflict_seq: u64,
        journal_sha256: String,
        live_sha256: String,
        /// `true` iff `live_sha256` came from the authoritative live shim ring of the same
        /// physical shim instance (`R30-01`); `false` for journal-vs-journal/intra-journal conflicts.
        live_is_authoritative: bool,
        detail: String,
    },
    /// Journal format, version, monotonic ordering, upper-bound, or premature EOF integrity error.
    Integrity { seq: Option<u64>, detail: String },
}

impl ReattachMergeError {
    pub fn seq(&self) -> Option<u64> {
        match self {
            Self::Conflict { conflict_seq, .. } => Some(*conflict_seq),
            Self::Integrity { seq, .. } => *seq,
        }
    }

    pub fn is_conflict(&self) -> bool {
        matches!(self, Self::Conflict { .. })
    }

    pub fn journal_sha256(&self) -> Option<&str> {
        match self {
            Self::Conflict { journal_sha256, .. } => Some(journal_sha256.as_str()),
            Self::Integrity { .. } => None,
        }
    }

    pub fn live_sha256(&self) -> Option<&str> {
        match self {
            Self::Conflict { live_sha256, .. } => Some(live_sha256.as_str()),
            Self::Integrity { .. } => None,
        }
    }

    pub fn live_is_authoritative(&self) -> bool {
        match self {
            Self::Conflict {
                live_is_authoritative,
                ..
            } => *live_is_authoritative,
            Self::Integrity { .. } => false,
        }
    }
}

impl std::fmt::Display for ReattachMergeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Conflict {
                conflict_seq,
                journal_sha256,
                live_sha256,
                detail,
                ..
            } => write!(
                f,
                "{detail} (conflict_seq={conflict_seq}, journal_sha256={journal_sha256}, live_sha256={live_sha256})"
            ),
            Self::Integrity { detail, .. } => f.write_str(detail),
        }
    }
}

/// Emits a structured [`DriverEvent::ReattachFrameConflict`] followed by a matching
/// `[reattach_frame_gap_detected]` error [`DriverEvent::Notice`] across all 6 shim-backed
/// providers whenever [`ReattachJournalRingMerger`] detects a conflict or integrity failure
/// BEFORE delivering any conflicting frame (`R29-01` / `R29-03` / `R30-01`).
pub async fn emit_reattach_merge_failure(
    evt_tx: &mpsc::Sender<DriverEvent>,
    err: &ReattachMergeError,
    shim_generation_id: &str,
    shim_instance_id: Option<&str>,
    fallback_seq: u64,
) {
    let conflict_seq = err.seq().unwrap_or(fallback_seq).max(1);
    let message = format!(
        "[reattach_frame_gap_detected] Attribution journal merge/conflict error at seq {conflict_seq} (fail-closed): {err}"
    );
    let _ = evt_tx
        .send(DriverEvent::ReattachFrameConflict {
            conflict_seq,
            shim_generation_id: shim_generation_id.to_string(),
            shim_instance_id: shim_instance_id.unwrap_or("").trim().to_string(),
            journal_sha256: err.journal_sha256().map(ToOwned::to_owned),
            live_sha256: err.live_sha256().map(ToOwned::to_owned),
            live_is_authoritative: err.live_is_authoritative(),
            message: message.clone(),
        })
        .await;
    let _ = evt_tx
        .send(DriverEvent::Notice {
            level: "error".into(),
            message,
        })
        .await;
}

/// Outcome of popping one frame from [`ReplaySpillQueue`], explicitly separating local replay
/// exhaustion (`Exhausted`) from a shim UDS transport disconnect (R27-02).
#[derive(Debug)]
pub enum ReplayPopOutcome {
    Frame(orbit_shim::ShimFrame),
    Exhausted,
}

fn verify_private_regular_file(path: &std::path::Path) -> bool {
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        return false;
    };
    !meta.file_type().is_symlink() && meta.is_file()
}

/// Streaming O(1)-RAM inspection of a deterministic pending attribution journal file (R27-01 /
/// R27-03 / R28-01 / R28-04). Strictly validates `header.version == ATTRIBUTION_JOURNAL_VERSION`
/// on the first non-empty record; returns `None` if missing, symlinked, unreadable, or invalid.
pub fn inspect_attribution_journal(path: &std::path::Path) -> Option<InspectedAttributionJournal> {
    use std::io::BufRead;
    if !verify_private_regular_file(path) {
        return None;
    }
    let file = std::fs::File::open(path).ok()?;
    let mut reader = std::io::BufReader::new(file);
    let mut line = String::new();
    let mut header: Option<AttributionJournalHeader> = None;
    let mut min_seq: Option<u64> = None;
    let mut max_seq: Option<u64> = None;
    let mut prev_seq_frame: Option<(u64, orbit_shim::ShimFrame)> = None;
    let mut contiguous_from_min = true;
    let mut frame_count = 0usize;
    let mut covered_intervals: Vec<(u64, u64)> = Vec::new();
    let mut has_conflict = false;
    let mut conflict_seq: Option<u64> = None;
    let mut conflict_digests: Vec<String> = Vec::new();
    let mut exit_preserved: Option<PreservedExitMetadata> = None;

    loop {
        line.clear();
        let n = reader.read_line(&mut line).ok()?;
        if n == 0 {
            break;
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            continue;
        }
        let Ok(rec) = serde_json::from_str::<AttributionJournalLine>(trimmed) else {
            // Tolerate a truncated final line if the previous process died mid-write; stop scan.
            break;
        };
        match rec {
            AttributionJournalLine::Header(h) => {
                if h.version != ATTRIBUTION_JOURNAL_VERSION
                    || h.agent_id.trim().is_empty()
                    || h.shim_generation_id.trim().is_empty()
                {
                    return None;
                }
                if let Some(ref existing) = header {
                    if existing != &h {
                        return None;
                    }
                } else {
                    header = Some(h);
                }
            }
            AttributionJournalLine::Frame { frame } => {
                // Header MUST precede any frame record (R28-04).
                header.as_ref()?;
                if let Some(seq) = frame.seq() {
                    if let Some((prev_seq, ref prev_frame)) = prev_seq_frame {
                        if seq < prev_seq {
                            has_conflict = true;
                            conflict_seq.get_or_insert(seq);
                        } else if seq == prev_seq {
                            if prev_frame != &frame {
                                has_conflict = true;
                                if conflict_seq.is_none() || conflict_seq == Some(seq) {
                                    conflict_seq.get_or_insert(seq);
                                    for d in [
                                        sha256_hex(&shim_frame_sha256(prev_frame)),
                                        sha256_hex(&shim_frame_sha256(&frame)),
                                    ] {
                                        if !conflict_digests.contains(&d) {
                                            conflict_digests.push(d);
                                        }
                                    }
                                }
                            }
                            continue;
                        } else if seq != prev_seq.saturating_add(1) {
                            contiguous_from_min = false;
                        }
                    }
                    frame_count += 1;
                    min_seq = Some(min_seq.map_or(seq, |cur| cur.min(seq)));
                    max_seq = Some(max_seq.map_or(seq, |cur| cur.max(seq)));
                    push_seq_to_intervals(&mut covered_intervals, seq);
                    prev_seq_frame = Some((seq, frame));
                } else {
                    frame_count += 1;
                }
            }
            AttributionJournalLine::ExitPreserved(meta) => {
                header.as_ref()?;
                exit_preserved = Some(meta);
            }
        }
    }

    let header = header?;
    merge_seq_intervals(&mut covered_intervals);
    if covered_intervals.len() > 1 {
        contiguous_from_min = false;
    }
    Some(InspectedAttributionJournal {
        path: path.to_path_buf(),
        header,
        min_seq,
        max_seq,
        frame_count,
        contiguous_from_min,
        covered_intervals,
        has_conflict,
        conflict_seq,
        conflict_digests,
        exit_preserved,
    })
}

/// Summary of an O(k)-RAM streaming k-way validation pass across one or more persisted attribution
/// journals (`R28-01` / `R28-03` / `N28-01` / `R30-01`).
#[derive(Debug, Clone, Default)]
pub struct StreamingJournalValidation {
    pub covered_intervals: Vec<(u64, u64)>,
    pub unique_frame_count: usize,
    pub min_seq: Option<u64>,
    pub max_seq: Option<u64>,
    /// Observed SHA-256 hex digests at explicitly probed conflict sequence numbers (`O(|probes|)` RAM).
    pub observed_digests: HashMap<u64, String>,
}

#[derive(Debug)]
struct JournalStreamCursor {
    file: AttributionSpillFile,
    peeked: Option<orbit_shim::ShimFrame>,
    last_seq: Option<u64>,
    exhausted: bool,
}

impl JournalStreamCursor {
    fn open(path: PathBuf, after_seq: u64) -> Result<Self, String> {
        let file = AttributionSpillFile::open_persisted_journal_for_read(path, after_seq)?;
        Ok(Self {
            file,
            peeked: None,
            last_seq: None,
            exhausted: false,
        })
    }

    fn ensure_peeked(&mut self) -> Result<Option<&orbit_shim::ShimFrame>, String> {
        if self.peeked.is_none() && !self.exhausted {
            match self.file.read_next_frame()? {
                Some(frame) => {
                    if let Some(seq) = frame.seq() {
                        if let Some(prev) = self.last_seq
                            && seq < prev
                        {
                            return Err(format!(
                                "non-monotonic frame seq {seq} after {prev} in attribution journal {}",
                                self.file.path.display()
                            ));
                        }
                        self.last_seq = Some(seq);
                    }
                    self.peeked = Some(frame);
                }
                None => {
                    self.exhausted = true;
                }
            }
        }
        Ok(self.peeked.as_ref())
    }
}

/// O(k)-RAM ordered k-way streaming merger across one or more persisted attribution journal files
/// (`R28-01` / `R28-03` / `R28-04` / `N28-01` / `R29-05`).
/// - Holds strictly at most 1 peeked frame per journal file plus 1 previously emitted frame.
/// - Emits frames in strictly ascending `seq` order.
/// - Deduplicates identical same-seq frames (both within a single file and across overlapping files).
/// - Optionally enforces an authoritative upper sequence watermark (`max_seq_bound`), rejecting
///   any out-of-bounds frame `seq > max_seq_bound` fail-closed (`R29-05`).
/// - Immediately fails closed (`Err`) on conflicting same-seq frames, unsupported header version,
///   or non-monotonic sequence numbers!
#[derive(Debug)]
pub struct AttributionJournalKWayStream {
    cursors: Vec<JournalStreamCursor>,
    last_emitted: Option<(u64, orbit_shim::ShimFrame)>,
    max_seq_bound: Option<u64>,
    finished: bool,
}

impl AttributionJournalKWayStream {
    pub fn open(paths: &[PathBuf], after_seq: u64) -> Result<Self, String> {
        Self::open_bounded(paths, after_seq, None)
    }

    pub fn open_bounded(
        paths: &[PathBuf],
        after_seq: u64,
        max_seq_bound: Option<u64>,
    ) -> Result<Self, String> {
        let mut cursors = Vec::with_capacity(paths.len());
        for path in paths {
            cursors.push(JournalStreamCursor::open(path.clone(), after_seq)?);
        }
        let finished = cursors.is_empty();
        Ok(Self {
            cursors,
            last_emitted: None,
            max_seq_bound,
            finished,
        })
    }

    pub fn is_exhausted(&self) -> bool {
        self.finished
    }

    /// Peeks the lowest sequence number across all non-exhausted journal cursors without consuming
    /// any frame (`O(k)` RAM). Returns `Ok(None)` when exhausted or when an unsequenced frame is next.
    pub fn peek_next_seq_checked(&mut self) -> Result<Option<u64>, ReattachMergeError> {
        if self.finished {
            return Ok(None);
        }
        let mut any_frame = false;
        let mut min_seq: Option<u64> = None;
        for cursor in &mut self.cursors {
            let last_seq_hint = cursor.last_seq;
            let frame_opt =
                cursor
                    .ensure_peeked()
                    .map_err(|detail| ReattachMergeError::Integrity {
                        seq: last_seq_hint,
                        detail,
                    })?;
            if let Some(frame) = frame_opt {
                any_frame = true;
                let Some(seq) = frame.seq() else {
                    return Ok(None);
                };
                min_seq = Some(min_seq.map_or(seq, |cur| cur.min(seq)));
            }
        }
        if !any_frame {
            self.finished = true;
            return Ok(None);
        }
        Ok(min_seq)
    }

    pub fn peek_next_seq(&mut self) -> Result<Option<u64>, String> {
        self.peek_next_seq_checked().map_err(|e| e.to_string())
    }

    /// Streams the next merged, deduplicated, conflict-checked frame in ascending `seq` order,
    /// returning a structured [`ReattachMergeError`] on conflict or integrity violation.
    pub fn next_frame_checked(&mut self) -> Result<ReplayPopOutcome, ReattachMergeError> {
        loop {
            if self.finished {
                return Ok(ReplayPopOutcome::Exhausted);
            }
            let mut min_seq: Option<u64> = None;
            let mut first_unsequenced_idx: Option<usize> = None;
            for (idx, cursor) in self.cursors.iter_mut().enumerate() {
                let last_seq_hint = cursor.last_seq;
                let frame_opt =
                    cursor
                        .ensure_peeked()
                        .map_err(|detail| ReattachMergeError::Integrity {
                            seq: last_seq_hint,
                            detail,
                        })?;
                if let Some(frame) = frame_opt {
                    match frame.seq() {
                        Some(seq) => {
                            min_seq = Some(min_seq.map_or(seq, |cur| cur.min(seq)));
                        }
                        None => {
                            if first_unsequenced_idx.is_none() {
                                first_unsequenced_idx = Some(idx);
                            }
                        }
                    }
                }
            }
            if let Some(uidx) = first_unsequenced_idx {
                if let Some(frame) = self.cursors[uidx].peeked.take() {
                    return Ok(ReplayPopOutcome::Frame(frame));
                }
                continue;
            }
            let Some(target_seq) = min_seq else {
                self.finished = true;
                return Ok(ReplayPopOutcome::Exhausted);
            };
            if let Some(max_seq) = self.max_seq_bound
                && target_seq > max_seq
            {
                return Err(ReattachMergeError::Integrity {
                    seq: Some(target_seq),
                    detail: format!(
                        "out-of-bounds frame seq {target_seq} exceeds authoritative exit watermark {max_seq} in persisted attribution journals"
                    ),
                });
            }

            let mut canonical: Option<orbit_shim::ShimFrame> = None;
            for cursor in &mut self.cursors {
                while cursor
                    .ensure_peeked()
                    .map_err(|detail| ReattachMergeError::Integrity {
                        seq: Some(target_seq),
                        detail,
                    })?
                    .and_then(orbit_shim::ShimFrame::seq)
                    == Some(target_seq)
                {
                    let Some(frame) = cursor.peeked.take() else {
                        break;
                    };
                    if let Some(ref canon) = canonical {
                        if canon != &frame {
                            let j_sha = sha256_hex(&shim_frame_sha256(canon));
                            let alt_sha = sha256_hex(&shim_frame_sha256(&frame));
                            return Err(ReattachMergeError::Conflict {
                                conflict_seq: target_seq,
                                journal_sha256: j_sha,
                                live_sha256: alt_sha,
                                live_is_authoritative: false,
                                detail: format!(
                                    "conflicting duplicate frame at seq {target_seq} in attribution journal {}",
                                    cursor.file.path.display()
                                ),
                            });
                        }
                    } else {
                        canonical = Some(frame);
                    }
                }
            }
            let Some(chosen) = canonical else {
                continue;
            };
            if let Some((prev_seq, ref prev_frame)) = self.last_emitted {
                if target_seq < prev_seq {
                    return Err(ReattachMergeError::Integrity {
                        seq: Some(target_seq),
                        detail: format!(
                            "out-of-order attribution journal frame seq {target_seq} after {prev_seq}"
                        ),
                    });
                }
                if target_seq == prev_seq {
                    if prev_frame != &chosen {
                        let j_sha = sha256_hex(&shim_frame_sha256(prev_frame));
                        let alt_sha = sha256_hex(&shim_frame_sha256(&chosen));
                        return Err(ReattachMergeError::Conflict {
                            conflict_seq: target_seq,
                            journal_sha256: j_sha,
                            live_sha256: alt_sha,
                            live_is_authoritative: false,
                            detail: format!(
                                "conflicting duplicate frame at seq {target_seq} across attribution journals"
                            ),
                        });
                    }
                    continue;
                }
            }
            self.last_emitted = Some((target_seq, chosen.clone()));
            return Ok(ReplayPopOutcome::Frame(chosen));
        }
    }

    /// Streams the next merged, deduplicated, conflict-checked frame in ascending `seq` order.
    pub fn next_frame(&mut self) -> Result<ReplayPopOutcome, String> {
        self.next_frame_checked().map_err(|e| e.to_string())
    }
}

/// Pass-1 O(k)-RAM streaming scan over `paths` (for frames `seq > after_seq`), verifying both
/// journal-vs-journal consistency AND optional overlap against the surviving shim's <= 256 live
/// ring digests (`R28-01` / `R28-04` / `R29-01` / `R29-03` / `R30-01`). Also captures frame
/// SHA-256 digests strictly for the bounded `digest_probe_seqs` set (persisted conflict seqs).
pub fn validate_attribution_journals_streaming_with_ring(
    paths: &[PathBuf],
    after_seq: u64,
    ring_digests: &HashMap<u64, [u8; 32]>,
    digest_probe_seqs: &std::collections::HashSet<u64>,
) -> Result<StreamingJournalValidation, ReattachMergeError> {
    let mut stream = AttributionJournalKWayStream::open(paths, after_seq)
        .map_err(|detail| ReattachMergeError::Integrity { seq: None, detail })?;
    let mut out = StreamingJournalValidation::default();
    while let ReplayPopOutcome::Frame(frame) = stream.next_frame_checked()? {
        out.unique_frame_count += 1;
        if let Some(seq) = frame.seq() {
            let needs_probe = digest_probe_seqs.contains(&seq);
            let live_digest_opt = ring_digests.get(&seq);
            if live_digest_opt.is_some() || needs_probe {
                let journal_digest = shim_frame_sha256(&frame);
                if let Some(live_digest) = live_digest_opt
                    && &journal_digest != live_digest
                {
                    return Err(ReattachMergeError::Conflict {
                        conflict_seq: seq,
                        journal_sha256: sha256_hex(&journal_digest),
                        live_sha256: sha256_hex(live_digest),
                        live_is_authoritative: true,
                        detail: format!(
                            "conflicting frame at seq {seq} between persisted attribution journal and live shim ring"
                        ),
                    });
                }
                if needs_probe {
                    out.observed_digests
                        .insert(seq, sha256_hex(&journal_digest));
                }
            }
            out.min_seq = Some(out.min_seq.map_or(seq, |cur| cur.min(seq)));
            out.max_seq = Some(out.max_seq.map_or(seq, |cur| cur.max(seq)));
            push_seq_to_intervals(&mut out.covered_intervals, seq);
        }
    }
    merge_seq_intervals(&mut out.covered_intervals);
    Ok(out)
}

/// Pass-1 O(k)-RAM streaming scan over `paths` (for frames `seq > after_seq`), returning merged
/// covered intervals and immediately failing closed on any same-seq conflict, unsupported version,
/// or non-monotonic journal (`R28-01` / `R28-04`).
pub fn validate_attribution_journals_streaming(
    paths: &[PathBuf],
    after_seq: u64,
) -> Result<StreamingJournalValidation, String> {
    validate_attribution_journals_streaming_with_ring(
        paths,
        after_seq,
        &HashMap::new(),
        &std::collections::HashSet::new(),
    )
    .map_err(|e| e.to_string())
}

/// Pass-1 O(k)-RAM strict contiguity, conflict, and authoritative upper-bound verification for
/// dead-shim offline recovery (`R28-03` / `N28-01` / `R29-05` / `R30-01`): verifies EVERY single
/// integer sequence number in `[from_seq..=through_seq]` is covered with zero head/internal/tail
/// holes, zero same-seq conflicts, AND zero out-of-bounds frames strictly greater than
/// `through_seq`, while optionally capturing SHA-256 digests at `digest_probe_seqs`.
pub fn verify_attribution_journals_full_range_with_digests(
    paths: &[PathBuf],
    from_seq: u64,
    through_seq: u64,
    digest_probe_seqs: &std::collections::HashSet<u64>,
) -> Result<(usize, HashMap<u64, String>), String> {
    let mut observed_digests = HashMap::new();
    if from_seq > through_seq {
        // R29-05: Even when no frames are required in `[from_seq..=through_seq]`, still verify
        // that matched journals contain ZERO out-of-bounds frames strictly after `through_seq`!
        let mut stream =
            AttributionJournalKWayStream::open_bounded(paths, through_seq, Some(through_seq))?;
        while let ReplayPopOutcome::Frame(_) = stream.next_frame()? {}
        return Ok((0, observed_digests));
    }
    let mut stream = AttributionJournalKWayStream::open_bounded(
        paths,
        from_seq.saturating_sub(1),
        Some(through_seq),
    )?;
    let mut expected = from_seq;
    let mut verified = 0usize;
    while expected <= through_seq {
        match stream.next_frame()? {
            ReplayPopOutcome::Frame(frame) => {
                let Some(seq) = frame.seq() else {
                    continue;
                };
                if seq < expected {
                    continue;
                }
                if seq > expected {
                    return Err(format!(
                        "missing frame(s) {expected}..={} in persisted attribution journals (expected contiguous {from_seq}..={through_seq})",
                        seq.saturating_sub(1)
                    ));
                }
                if digest_probe_seqs.contains(&seq) {
                    observed_digests.insert(seq, sha256_hex(&shim_frame_sha256(&frame)));
                }
                verified += 1;
                if expected == u64::MAX {
                    break;
                }
                expected = expected.saturating_add(1);
            }
            ReplayPopOutcome::Exhausted => {
                return Err(format!(
                    "missing tail frame(s) {expected}..={through_seq} in persisted attribution journals (expected contiguous {from_seq}..={through_seq})"
                ));
            }
        }
    }
    // R29-05: Drain remaining stream under `max_seq_bound = Some(through_seq)` so any frame
    // strictly after `through_seq` (e.g. forged seq 9/10 past exit watermark 8) fails closed!
    while let ReplayPopOutcome::Frame(_) = stream.next_frame()? {}
    Ok((verified, observed_digests))
}

pub fn verify_attribution_journals_full_range(
    paths: &[PathBuf],
    from_seq: u64,
    through_seq: u64,
) -> Result<usize, String> {
    verify_attribution_journals_full_range_with_digests(
        paths,
        from_seq,
        through_seq,
        &std::collections::HashSet::new(),
    )
    .map(|(n, _)| n)
}

/// Action returned by [`ReattachJournalRingMerger::accept_ring_frame`] when reconciling a live
/// `shim.rx` frame against cold-reattach persisted attribution journals (`R28-01` / `R29-01`).
#[derive(Debug)]
pub enum RingFrameAction {
    Emit(orbit_shim::ShimFrame),
    SkipDuplicate,
}

/// Strict O(k)-RAM lock-step two-pointer merger reconciling multi-segment persisted attribution
/// journals with the surviving shim's live 256-frame `shim.rx` replay ring across all 6 providers
/// (`R28-01` / `R28-04` / `R29-01` / `R29-03`).
/// - Pure pre-ring journal prefix (`j_seq < ring_earliest_seq`, or when `ring_earliest_seq == 0`)
///   streams immediately in ascending order without blocking on `shim.rx`.
/// - Once `j_seq >= ring_earliest_seq` (overlapping the live shim ring), NEVER emits journal frames
///   ahead of `shim.rx`: instead pairs every overlapping frame `(journal_frame, live_frame)` at the
///   exact sequence number `s` BEFORE emitting `s` or any subsequent frame (including end-of-turn
///   RPCs!), emitting once when identical and immediately failing closed with a structured
///   [`ReattachMergeError::Conflict`] carrying `(conflict_seq, journal_sha256, live_sha256)` on any
///   mismatch — using zero digest HashMap (strictly O(k) RAM).
/// - When journals have a disjoint hole covered by the ring (e.g. journals `5..=261`, `300..=517`
///   with ring `262..=517`), emits `5..=261` from journal, pauses at `300 >= 262`, emits `262..=299`
///   from `shim.rx`, and lock-step verifies `300..=517` before handing off to live tail `518+`.
#[derive(Debug, Default)]
pub struct ReattachJournalRingMerger {
    journal: Option<AttributionJournalKWayStream>,
    last_delivered_seq: u64,
    ring_earliest_seq: u64,
    ring_latest_seq: u64,
    held_ring_frame: Option<orbit_shim::ShimFrame>,
    required_frame_digests: HashMap<u64, RequiredFrameDigestCheck>,
}

impl ReattachJournalRingMerger {
    pub fn from_reattach_state(
        is_reattached: bool,
        paths: &[PathBuf],
        boot_seq: u64,
        ring_earliest_seq: u64,
        ring_latest_seq: u64,
    ) -> Result<Self, ReattachMergeError> {
        let journal = if is_reattached && !paths.is_empty() {
            Some(
                AttributionJournalKWayStream::open(paths, boot_seq)
                    .map_err(|detail| ReattachMergeError::Integrity { seq: None, detail })?,
            )
        } else {
            None
        };
        Ok(Self {
            journal,
            last_delivered_seq: boot_seq,
            ring_earliest_seq,
            ring_latest_seq,
            held_ring_frame: None,
            required_frame_digests: HashMap::new(),
        })
    }

    pub fn with_required_frame_digests(
        mut self,
        required_frame_digests: HashMap<u64, RequiredFrameDigestCheck>,
    ) -> Self {
        self.required_frame_digests = required_frame_digests;
        self
    }

    fn verify_required_digest(
        &self,
        frame: &orbit_shim::ShimFrame,
        from_live_ring: bool,
    ) -> Result<(), ReattachMergeError> {
        let Some(seq) = frame.seq() else {
            return Ok(());
        };
        let Some(check) = self.required_frame_digests.get(&seq) else {
            return Ok(());
        };
        let cand = sha256_hex(&shim_frame_sha256(frame));
        if let Some(expected) = check
            .expected_sha256
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            // R31-03: Authoritative `expected_sha256` from the live shim ring is the sole
            // truth for this sequence — NEVER reject it due to a stale matching entry in
            // `rejected_sha256s` from an earlier journal-only dispute.
            if !cand.eq_ignore_ascii_case(expected) {
                return Err(ReattachMergeError::Conflict {
                    conflict_seq: seq,
                    journal_sha256: cand,
                    live_sha256: expected.to_string(),
                    live_is_authoritative: true,
                    detail: format!(
                        "reattached frame at seq {seq} disagrees with persisted authoritative conflict digest"
                    ),
                });
            }
            return Ok(());
        }
        if !check.rejected_sha256s.is_empty() {
            if !from_live_ring
                && check
                    .rejected_sha256s
                    .iter()
                    .any(|r| r.trim().eq_ignore_ascii_case(&cand))
            {
                return Err(ReattachMergeError::Conflict {
                    conflict_seq: seq,
                    journal_sha256: cand,
                    live_sha256: String::new(),
                    live_is_authoritative: false,
                    detail: format!(
                        "reattached journal frame at seq {seq} matches previously disputed conflict digest without live-ring authority"
                    ),
                });
            }
            return Ok(());
        }
        // R31-01: Legacy conflict without structured digests MUST fail closed unless adjudicated
        // directly by the authoritative same-instance live shim ring!
        if check.require_live_ring_if_unconstrained && !from_live_ring {
            return Err(ReattachMergeError::Conflict {
                conflict_seq: seq,
                journal_sha256: cand,
                live_sha256: String::new(),
                live_is_authoritative: false,
                detail: format!(
                    "reattached journal frame at seq {seq} cannot resolve legacy conflict without persisted digest or live-ring authority"
                ),
            });
        }
        Ok(())
    }

    fn has_live_ring(&self) -> bool {
        self.ring_earliest_seq > 0 && self.ring_latest_seq >= self.ring_earliest_seq
    }

    pub fn has_pending_local_or_held(&self) -> bool {
        self.journal.as_ref().is_some_and(|j| !j.is_exhausted()) || self.held_ring_frame.is_some()
    }

    /// Returns `true` ONLY when the next frame should be popped directly from the persisted journal
    /// stream BEFORE reading `shim.rx`:
    /// - When a ring frame `held_seq` is already held: ONLY while `j_seq < held_seq` (strictly
    ///   less, so `j_seq == held_seq` proceeds to lock-step comparison in [`Self::accept_ring_frame`]).
    /// - When no ring frame is held and a live ring is present (`ring_earliest_seq > 0`): ONLY for
    ///   strictly pre-ring journal frames (`j_seq < ring_earliest_seq`), NEVER emitting overlapping
    ///   frames `j_seq >= ring_earliest_seq` ahead of `shim.rx` (`R29-01`)!
    /// - When no live ring bounds exist (`ring_earliest_seq == 0`, e.g. mock sockets): drains
    ///   journal frames immediately without blocking.
    pub fn should_pop_journal_before_ring(&mut self) -> Result<bool, ReattachMergeError> {
        let Some(ref mut journal) = self.journal else {
            return Ok(false);
        };
        let next_seq_opt = journal.peek_next_seq_checked()?;
        if journal.is_exhausted() {
            self.journal = None;
            return Ok(false);
        }
        let Some(j_seq) = next_seq_opt else {
            return Ok(true);
        };
        if let Some(held_seq) = self
            .held_ring_frame
            .as_ref()
            .and_then(orbit_shim::ShimFrame::seq)
        {
            return Ok(j_seq < held_seq);
        }
        if self.has_live_ring() {
            return Ok(j_seq < self.ring_earliest_seq);
        }
        Ok(true)
    }

    /// Pops one frame from the merged persisted journal stream.
    pub fn pop_next_journal_frame(&mut self) -> Result<ReplayPopOutcome, ReattachMergeError> {
        let popped = {
            let Some(ref mut journal) = self.journal else {
                return Ok(ReplayPopOutcome::Exhausted);
            };
            let res = journal.next_frame_checked()?;
            if journal.is_exhausted() {
                self.journal = None;
            }
            res
        };
        match popped {
            ReplayPopOutcome::Frame(frame) => {
                self.verify_required_digest(&frame, false)?;
                if let Some(seq) = frame.seq() {
                    self.last_delivered_seq = self.last_delivered_seq.max(seq);
                }
                Ok(ReplayPopOutcome::Frame(frame))
            }
            ReplayPopOutcome::Exhausted => {
                self.journal = None;
                Ok(ReplayPopOutcome::Exhausted)
            }
        }
    }

    /// Handles `shim.rx` reaching EOF (`None`): fails closed if unverified overlapping journal
    /// frames (`j_seq >= ring_earliest_seq`) remain unread instead of emitting unverified data
    /// (`R29-01`), otherwise drains any pre-ring / mock-socket journal frames cleanly.
    pub fn on_rx_eof(&mut self) -> Result<ReplayPopOutcome, ReattachMergeError> {
        if let Some(ref mut journal) = self.journal {
            let next_seq_opt = journal.peek_next_seq_checked()?;
            if journal.is_exhausted() {
                self.journal = None;
                return Ok(ReplayPopOutcome::Exhausted);
            }
            if let Some(j_seq) = next_seq_opt
                && self.has_live_ring()
                && j_seq >= self.ring_earliest_seq
            {
                return Err(ReattachMergeError::Integrity {
                    seq: Some(j_seq),
                    detail: format!(
                        "shim stream ended before verifying overlapping persisted journal frame at seq {j_seq}"
                    ),
                });
            }
            return self.pop_next_journal_frame();
        }
        Ok(ReplayPopOutcome::Exhausted)
    }

    /// Returns `true` when the next receive iteration should pull locally (either a strictly
    /// pre-ring/pre-held journal frame or a previously held `shim.rx` frame) BEFORE polling `shim.rx`.
    pub fn should_pop_before_rx(&mut self) -> Result<bool, ReattachMergeError> {
        if self.should_pop_journal_before_ring()? {
            return Ok(true);
        }
        Ok(self.held_ring_frame.is_some())
    }

    /// Executes one local pull step (matching [`Self::should_pop_before_rx`]), returning:
    /// - `Ok(Some(RingFrameAction::Emit(frame)))` to process `frame`,
    /// - `Ok(Some(RingFrameAction::SkipDuplicate))` or `Ok(None)` to loop back to `select!`,
    /// - `Err(err)` on any journal conflict, version error, or lock-step ring-vs-journal mismatch.
    pub fn pop_ready_before_rx(&mut self) -> Result<Option<RingFrameAction>, ReattachMergeError> {
        if self.should_pop_journal_before_ring()? {
            return match self.pop_next_journal_frame()? {
                ReplayPopOutcome::Frame(frame) => Ok(Some(RingFrameAction::Emit(frame))),
                ReplayPopOutcome::Exhausted => Ok(Some(RingFrameAction::SkipDuplicate)),
            };
        }
        if let Some(held) = self.take_held_ring_frame() {
            return Ok(Some(self.accept_ring_frame(held)?));
        }
        Ok(None)
    }

    /// Pops a previously held `shim.rx` frame (held while draining earlier journal frames) so the
    /// receive loop processes it before polling `shim.rx` again.
    pub fn take_held_ring_frame(&mut self) -> Option<orbit_shim::ShimFrame> {
        self.held_ring_frame.take()
    }

    /// Reconciles one frame arriving from `shim.rx` in strict lock-step against any pending merged
    /// journal frame BEFORE emission, enforcing exact ascending order, zero duplicates, and
    /// immediate pre-emission conflict blocking (`R28-01` / `R29-01` / `R29-03`).
    pub fn accept_ring_frame(
        &mut self,
        frame: orbit_shim::ShimFrame,
    ) -> Result<RingFrameAction, ReattachMergeError> {
        if matches!(frame, orbit_shim::ShimFrame::Exited { .. }) {
            if let Some(ref mut journal) = self.journal {
                let next_seq_opt = journal.peek_next_seq_checked()?;
                if journal.is_exhausted() {
                    self.journal = None;
                } else {
                    if let Some(j_seq) = next_seq_opt
                        && self.has_live_ring()
                        && j_seq >= self.ring_earliest_seq
                    {
                        return Err(ReattachMergeError::Integrity {
                            seq: Some(j_seq),
                            detail: format!(
                                "surviving shim exited before verifying overlapping persisted journal frame at seq {j_seq}"
                            ),
                        });
                    }
                    if let ReplayPopOutcome::Frame(j_frame) = self.pop_next_journal_frame()? {
                        self.held_ring_frame = Some(frame);
                        return Ok(RingFrameAction::Emit(j_frame));
                    }
                }
            }
            return Ok(RingFrameAction::Emit(frame));
        }

        if let Some(seq) = frame.seq() {
            if let Some(ref mut journal) = self.journal
                && let Some(j_seq) = journal.peek_next_seq_checked()?
            {
                if j_seq == seq {
                    if let ReplayPopOutcome::Frame(j_frame) = journal.next_frame_checked()?
                        && j_frame != frame
                    {
                        let journal_sha256 = sha256_hex(&shim_frame_sha256(&j_frame));
                        let live_sha256 = sha256_hex(&shim_frame_sha256(&frame));
                        return Err(ReattachMergeError::Conflict {
                            conflict_seq: seq,
                            journal_sha256,
                            live_sha256,
                            live_is_authoritative: true,
                            detail: format!(
                                "conflicting frame at seq {seq} between persisted attribution journal and live shim ring"
                            ),
                        });
                    }
                    if journal.is_exhausted() {
                        self.journal = None;
                    }
                    self.verify_required_digest(&frame, true)?;
                    self.last_delivered_seq = self.last_delivered_seq.max(seq);
                    return Ok(RingFrameAction::Emit(frame));
                }
                if j_seq < seq
                    && let ReplayPopOutcome::Frame(j_frame) = self.pop_next_journal_frame()?
                {
                    self.held_ring_frame = Some(frame);
                    return Ok(RingFrameAction::Emit(j_frame));
                }
            }
            self.verify_required_digest(&frame, true)?;
            self.last_delivered_seq = self.last_delivered_seq.max(seq);
        }
        Ok(RingFrameAction::Emit(frame))
    }

    pub fn clear(&mut self) {
        self.journal = None;
        self.held_ring_frame = None;
    }
}

/// Loads all frames with `seq > after_seq` (or unsequenced) from a verified attribution journal
/// file in strict ascending, deduplicated, version-checked order.
pub fn load_attribution_journal_frames(
    path: &std::path::Path,
    after_seq: u64,
) -> Result<Vec<orbit_shim::ShimFrame>, String> {
    let mut stream =
        AttributionJournalKWayStream::open(std::slice::from_ref(&path.to_path_buf()), after_seq)?;
    let mut out = Vec::new();
    while let ReplayPopOutcome::Frame(frame) = stream.next_frame()? {
        out.push(frame);
    }
    Ok(out)
}

/// Lists all valid persisted attribution journals in `dir` matching `prefix` (`pending_attr_<hash>`),
/// sorted in ascending `(min_seq, filename)` order (R27-01 / R27-03).
pub fn list_attribution_journals(
    dir: &std::path::Path,
    prefix: &str,
) -> Vec<InspectedAttributionJournal> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let needle = format!("{prefix}_");
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !name.starts_with(&needle) || !name.ends_with(".jsonl") {
            continue;
        }
        if let Some(inspected) = inspect_attribution_journal(&path) {
            out.push(inspected);
        }
    }
    out.sort_by(|a, b| {
        a.min_seq
            .unwrap_or(u64::MAX)
            .cmp(&b.min_seq.unwrap_or(u64::MAX))
            .then_with(|| a.path.cmp(&b.path))
    });
    out
}

static ATTRIBUTION_JOURNAL_EPOCH: std::sync::atomic::AtomicU64 =
    std::sync::atomic::AtomicU64::new(1);

/// Monotonic process-wide epoch bumped whenever a new cross-process attribution journal is created
/// on disk, allowing steady-state `shim_cursor` commits to skip redundant `read_dir` scans once an
/// agent's journal directory has been verified empty.
pub fn attribution_journal_epoch() -> u64 {
    ATTRIBUTION_JOURNAL_EPOCH.load(std::sync::atomic::Ordering::Acquire)
}

/// Deletes persisted attribution journals matching `prefix` in `dir` whose frames are completely
/// covered by `confirmed_cursor` (`max_seq <= confirmed_cursor`, or empty with no `ExitPreserved`),
/// returning `(removed_count, remaining_uncovered_count)` (R27-01 / R27-03).
pub fn cleanup_confirmed_attribution_journals_with_remaining(
    dir: &std::path::Path,
    prefix: &str,
    confirmed_cursor: u64,
) -> (usize, usize) {
    let mut removed = 0usize;
    let mut remaining = 0usize;
    for j in list_attribution_journals(dir, prefix) {
        let covered = match j.max_seq {
            Some(max_s) => max_s <= confirmed_cursor,
            None => j.frame_count == 0 && j.exit_preserved.is_none(),
        };
        if covered && std::fs::remove_file(&j.path).is_ok() {
            removed += 1;
        } else {
            remaining += 1;
        }
    }
    (removed, remaining)
}

/// Deletes persisted attribution journals matching `prefix` in `dir` whose frames are completely
/// covered by `confirmed_cursor` (`max_seq <= confirmed_cursor`, or empty with no `ExitPreserved`),
/// returning the number of removed files (R27-01 / R27-03).
pub fn cleanup_confirmed_attribution_journals(
    dir: &std::path::Path,
    prefix: &str,
    confirmed_cursor: u64,
) -> usize {
    cleanup_confirmed_attribution_journals_with_remaining(dir, prefix, confirmed_cursor).0
}

/// Ordered NDJSON spill / deterministic cross-process journal file backing
/// [`PendingAttributionBuffer`] and [`ReplaySpillQueue`] (R26-03 / R27-01 / R27-02 / R27-03 / R27-04).
#[derive(Debug)]
struct AttributionSpillFile {
    path: PathBuf,
    writer: Option<std::fs::File>,
    reader: Option<std::io::BufReader<std::fs::File>>,
    /// Number of frames waiting to be read from `seek_start_offset` on replay.
    spilled_count: usize,
    /// Total frames written into this file from byte 0 (includes RAM-cached head in journal mode).
    total_written_frames: usize,
    /// Remaining frames to pop before EOF (known for in-process writes; `None` for cold-reattach
    /// streaming reads that terminate strictly at EOF).
    remaining_count: Option<usize>,
    /// Total bytes written to this file (enforces `max_spill_bytes` cap).
    spilled_bytes: u64,
    /// Byte offset right after the header line (where frame #1 begins).
    first_frame_offset: u64,
    /// Byte offset where online tail replay begins (right after the RAM-resident `1..=512` head).
    seek_start_offset: u64,
    /// Skip any frame with `seq <= after_seq_filter` during cold-reattach journal replay.
    after_seq_filter: u64,
    /// `true` when lines use `AttributionJournalLine` JSON envelope; `false` for legacy raw frames.
    journal_envelope: bool,
    /// `true` for process-local temp spill files (`with_limits`); `false` for deterministic
    /// cross-process journals reclaimed by `orbit-daemon` strictly after cursor commit.
    unlink_on_drop: bool,
}

impl AttributionSpillFile {
    fn create_temp_in(dir: &std::path::Path) -> Result<Self, String> {
        use std::fs::OpenOptions;
        let pid = std::process::id();
        for _ in 0..16 {
            let seq = ATTRIBUTION_SPILL_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let path = dir.join(format!(".orbit-attr-spill-{pid}-{seq}.jsonl"));
            let mut opts = OpenOptions::new();
            opts.create_new(true).read(true).write(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600);
            }
            match opts.open(&path) {
                Ok(file) => {
                    return Ok(Self {
                        path,
                        writer: Some(file),
                        reader: None,
                        spilled_count: 0,
                        total_written_frames: 0,
                        remaining_count: None,
                        spilled_bytes: 0,
                        first_frame_offset: 0,
                        seek_start_offset: 0,
                        after_seq_filter: 0,
                        journal_envelope: false,
                        unlink_on_drop: true,
                    });
                }
                Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(err) => {
                    return Err(format!(
                        "failed to create pending attribution spill file {}: {err}",
                        path.display()
                    ));
                }
            }
        }
        Err(format!(
            "failed to allocate unique pending attribution spill file in {}",
            dir.display()
        ))
    }

    fn create_persistent_journal(
        cfg: &AttributionJournalConfig,
        first_seq: u64,
        first_frame: &orbit_shim::ShimFrame,
        max_spill_bytes: u64,
        cached_in_ram: bool,
    ) -> Result<Self, String> {
        use std::fs::OpenOptions;
        use std::io::Write;
        let header = AttributionJournalHeader {
            version: ATTRIBUTION_JOURNAL_VERSION,
            agent_id: cfg.agent_id.clone(),
            shim_generation_id: cfg.shim_generation_id.clone(),
            shim_instance_id: cfg.shim_instance_id.clone(),
            exit_ledger_path: cfg.exit_ledger_path.clone(),
        };
        let mut combined = serde_json::to_string(&AttributionJournalLine::Header(header))
            .map_err(|err| format!("failed to serialize attribution journal header: {err}"))?;
        combined.push('\n');
        let header_len = combined.len() as u64;
        let frame_line = serde_json::to_string(&AttributionJournalLine::Frame {
            frame: first_frame.clone(),
        })
        .map_err(|err| format!("failed to serialize spilled shim frame: {err}"))?;
        combined.push_str(&frame_line);
        combined.push('\n');
        let total_len = combined.len() as u64;
        if total_len > max_spill_bytes {
            return Err(format!(
                "pending attribution disk spill limit ({max_spill_bytes} bytes) exceeded"
            ));
        }

        for attempt in 0..32u32 {
            let file_name = if attempt == 0 {
                format!("{}_{first_seq}.jsonl", cfg.prefix)
            } else {
                format!("{}_{first_seq}_{attempt}.jsonl", cfg.prefix)
            };
            let path = cfg.dir.join(file_name);
            let mut opts = OpenOptions::new();
            opts.create_new(true).read(true).write(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600);
            }
            match opts.open(&path) {
                Ok(mut file) => {
                    // Write both Header and Frame #1 in one atomic `write_all` before bumping
                    // `ATTRIBUTION_JOURNAL_EPOCH` so concurrent `cleanup_confirmed_attribution_journals`
                    // can never observe a header-only (`frame_count == 0`) journal on disk.
                    if let Err(err) = file.write_all(combined.as_bytes()) {
                        drop(file);
                        let _ = std::fs::remove_file(&path);
                        return Err(format!(
                            "failed to write attribution journal header {}: {err}",
                            path.display()
                        ));
                    }
                    ATTRIBUTION_JOURNAL_EPOCH.fetch_add(1, std::sync::atomic::Ordering::Release);
                    return Ok(Self {
                        path,
                        writer: Some(file),
                        reader: None,
                        spilled_count: usize::from(!cached_in_ram),
                        total_written_frames: 1,
                        remaining_count: None,
                        spilled_bytes: total_len,
                        first_frame_offset: header_len,
                        seek_start_offset: if cached_in_ram { total_len } else { header_len },
                        after_seq_filter: 0,
                        journal_envelope: true,
                        unlink_on_drop: false,
                    });
                }
                Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(err) => {
                    return Err(format!(
                        "failed to create persistent attribution journal {}: {err}",
                        path.display()
                    ));
                }
            }
        }
        Err(format!(
            "failed to allocate deterministic attribution journal in {}",
            cfg.dir.display()
        ))
    }

    fn open_persisted_journal_for_read(path: PathBuf, after_seq: u64) -> Result<Self, String> {
        use std::io::BufRead;
        if !verify_private_regular_file(&path) {
            return Err(format!(
                "persisted attribution journal {} is missing or invalid",
                path.display()
            ));
        }
        let file = std::fs::File::open(&path).map_err(|err| {
            format!(
                "failed to open persisted attribution journal {}: {err}",
                path.display()
            )
        })?;
        let mut reader = std::io::BufReader::new(file);
        let mut line = String::new();
        let mut validated_header: Option<AttributionJournalHeader> = None;
        loop {
            line.clear();
            let n = reader.read_line(&mut line).map_err(|err| {
                format!(
                    "failed to read header of persisted attribution journal {}: {err}",
                    path.display()
                )
            })?;
            if n == 0 {
                break;
            }
            let trimmed = line.trim_end_matches(['\r', '\n']);
            if trimmed.is_empty() {
                continue;
            }
            match serde_json::from_str::<AttributionJournalLine>(trimmed) {
                Ok(AttributionJournalLine::Header(h)) => {
                    if h.version != ATTRIBUTION_JOURNAL_VERSION {
                        return Err(format!(
                            "unsupported attribution journal version {} in {} (expected {ATTRIBUTION_JOURNAL_VERSION})",
                            h.version,
                            path.display()
                        ));
                    }
                    if h.agent_id.trim().is_empty() || h.shim_generation_id.trim().is_empty() {
                        return Err(format!(
                            "attribution journal {} has empty agent_id or shim_generation_id header",
                            path.display()
                        ));
                    }
                    validated_header = Some(h);
                    break;
                }
                _ => {
                    return Err(format!(
                        "persisted attribution journal {} does not start with a valid version-{ATTRIBUTION_JOURNAL_VERSION} header",
                        path.display()
                    ));
                }
            }
        }
        if validated_header.is_none() {
            return Err(format!(
                "persisted attribution journal {} is empty or missing header",
                path.display()
            ));
        }
        Ok(Self {
            path,
            writer: None,
            reader: Some(reader),
            spilled_count: 0,
            total_written_frames: 0,
            remaining_count: None,
            spilled_bytes: 0,
            first_frame_offset: 0,
            seek_start_offset: 0,
            after_seq_filter: after_seq,
            journal_envelope: true,
            unlink_on_drop: false,
        })
    }

    fn append_frame(
        &mut self,
        frame: &orbit_shim::ShimFrame,
        max_spill_bytes: u64,
        cached_in_ram: bool,
    ) -> Result<(), String> {
        use std::io::Write;
        let mut line = if self.journal_envelope {
            serde_json::to_string(&AttributionJournalLine::Frame {
                frame: frame.clone(),
            })
        } else {
            serde_json::to_string(frame)
        }
        .map_err(|err| format!("failed to serialize spilled shim frame: {err}"))?;
        line.push('\n');
        let line_len = line.len() as u64;
        if self.spilled_bytes.saturating_add(line_len) > max_spill_bytes {
            return Err(format!(
                "pending attribution disk spill limit ({max_spill_bytes} bytes) exceeded"
            ));
        }
        let writer = self
            .writer
            .as_mut()
            .ok_or_else(|| "pending attribution spill writer is not open".to_string())?;
        // Write directly to the OS file descriptor (zero userspace BufWriter delay) so an abrupt
        // daemon process exit (`_exit` / `SIGKILL`) NEVER loses already-accepted frames (R27-01).
        writer
            .write_all(line.as_bytes())
            .map_err(|err| format!("failed to write pending attribution spill file: {err}"))?;
        self.total_written_frames += 1;
        if self.journal_envelope && self.total_written_frames == 1 {
            ATTRIBUTION_JOURNAL_EPOCH.fetch_add(1, std::sync::atomic::Ordering::Release);
        }
        self.spilled_bytes = self.spilled_bytes.saturating_add(line_len);
        if cached_in_ram {
            self.seek_start_offset = self.spilled_bytes;
        } else {
            self.spilled_count += 1;
        }
        Ok(())
    }

    fn append_exit_preserved(&mut self, meta: PreservedExitMetadata) -> Result<(), String> {
        use std::io::Write;
        if !self.journal_envelope {
            return Ok(());
        }
        let mut line = serde_json::to_string(&AttributionJournalLine::ExitPreserved(meta))
            .map_err(|err| format!("failed to serialize exit-preserved metadata: {err}"))?;
        line.push('\n');
        let writer = self
            .writer
            .as_mut()
            .ok_or_else(|| "pending attribution spill writer is not open".to_string())?;
        writer
            .write_all(line.as_bytes())
            .map_err(|err| format!("failed to write exit-preserved metadata: {err}"))?;
        let _ = writer.sync_data();
        self.unlink_on_drop = false;
        ATTRIBUTION_JOURNAL_EPOCH.fetch_add(1, std::sync::atomic::Ordering::Release);
        Ok(())
    }

    fn finish_for_read(&mut self, from_first_frame: bool) -> Result<(), String> {
        use std::io::{Seek, SeekFrom};
        let mut file = self
            .writer
            .take()
            .ok_or_else(|| "pending attribution spill writer already closed".to_string())?;
        let offset = if from_first_frame {
            self.remaining_count = Some(self.total_written_frames);
            self.first_frame_offset
        } else {
            self.remaining_count = Some(self.spilled_count);
            self.seek_start_offset
        };
        file.seek(SeekFrom::Start(offset))
            .map_err(|err| format!("failed to rewind pending attribution spill file: {err}"))?;
        self.reader = Some(std::io::BufReader::new(file));
        Ok(())
    }

    fn is_known_exhausted(&self) -> bool {
        self.remaining_count == Some(0)
    }

    fn read_next_frame(&mut self) -> Result<Option<orbit_shim::ShimFrame>, String> {
        use std::io::BufRead;
        if self.remaining_count == Some(0) {
            return Ok(None);
        }
        let Some(reader) = self.reader.as_mut() else {
            return Ok(None);
        };
        let mut line = String::new();
        loop {
            line.clear();
            let n = reader
                .read_line(&mut line)
                .map_err(|err| format!("failed to read pending attribution spill file: {err}"))?;
            if n == 0 {
                self.remaining_count = Some(0);
                return Ok(None);
            }
            let trimmed = line.trim_end_matches(['\r', '\n']);
            if trimmed.is_empty() {
                continue;
            }
            let frame = if self.journal_envelope {
                match serde_json::from_str::<AttributionJournalLine>(trimmed) {
                    Ok(AttributionJournalLine::Frame { frame }) => frame,
                    Ok(AttributionJournalLine::Header(_))
                    | Ok(AttributionJournalLine::ExitPreserved(_)) => continue,
                    Err(err) => {
                        if self.remaining_count.is_none() {
                            // Cold-reattach streaming recovery: tolerate a torn trailing line from
                            // an abrupt OS crash without aborting earlier complete frames.
                            self.remaining_count = Some(0);
                            return Ok(None);
                        }
                        return Err(format!(
                            "corrupt NDJSON line in pending attribution journal: {err}"
                        ));
                    }
                }
            } else {
                serde_json::from_str::<orbit_shim::ShimFrame>(trimmed).map_err(|err| {
                    format!("corrupt NDJSON line in pending attribution spill file: {err}")
                })?
            };
            if let Some(rem) = self.remaining_count.as_mut() {
                *rem = rem.saturating_sub(1);
            }
            if self.after_seq_filter > 0 && frame.seq().is_some_and(|s| s <= self.after_seq_filter)
            {
                continue;
            }
            return Ok(Some(frame));
        }
    }
}

impl Drop for AttributionSpillFile {
    fn drop(&mut self) {
        self.writer.take();
        self.reader.take();
        if self.unlink_on_drop {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

#[derive(Debug)]
enum ReplaySegment {
    Mem(VecDeque<orbit_shim::ShimFrame>),
    Spill(AttributionSpillFile),
    MergedJournals(Box<AttributionJournalKWayStream>),
}

/// Bounded-RAM FIFO replay queue fed from [`PendingAttributionBuffer`] or persisted cold-reattach
/// attribution journals (R26-01 / R26-02 / R26-03 / R27-01 / R27-02 / R27-04 / R28-01).
/// Keeps strictly at most [`PendingAttributionBuffer::MAX_MEM_FRAMES`] (512) frames resident in
/// memory at once (`mem_len() <= 512`), streams spilled tails and cold-reattach journals
/// line-by-line via O(k)-RAM k-way merge with deduplication and conflict detection, and explicitly
/// returns [`ReplayPopOutcome::Exhausted`] on local EOF so callers never confuse replay completion
/// with shim transport disconnect!
#[derive(Debug, Default)]
pub struct ReplaySpillQueue {
    segments: VecDeque<ReplaySegment>,
}

impl ReplaySpillQueue {
    /// Preloads verified persisted attribution journal files on cold reattach using an O(k)-RAM
    /// ordered k-way merger (`AttributionJournalKWayStream`), streaming frames strictly newer than
    /// `after_seq` (`seq > after_seq`) in strictly ascending, deduplicated, conflict-checked order
    /// with `0` frames loaded upfront into RAM (R27-01 / R28-01 / R28-04).
    pub fn from_persisted_journals(paths: &[PathBuf], after_seq: u64) -> Result<Self, String> {
        let mut queue = Self::default();
        if !paths.is_empty() {
            let stream = AttributionJournalKWayStream::open(paths, after_seq)?;
            queue
                .segments
                .push_back(ReplaySegment::MergedJournals(Box::new(stream)));
        }
        Ok(queue)
    }

    pub fn is_empty(&self) -> bool {
        self.segments.is_empty()
    }

    pub fn mem_len(&self) -> usize {
        self.segments
            .iter()
            .map(|seg| match seg {
                ReplaySegment::Mem(q) => q.len(),
                ReplaySegment::Spill(_) | ReplaySegment::MergedJournals(_) => 0,
            })
            .sum()
    }

    pub fn push_frame(&mut self, frame: orbit_shim::ShimFrame) {
        if let Some(ReplaySegment::Mem(q)) = self.segments.back_mut() {
            q.push_back(frame);
        } else {
            let mut q = VecDeque::with_capacity(1);
            q.push_back(frame);
            self.segments.push_back(ReplaySegment::Mem(q));
        }
    }

    /// Pops the next frame in FIFO order, explicitly returning [`ReplayPopOutcome::Exhausted`]
    /// when local replay finishes (R27-02). Drops exhausted `Spill` segments immediately on their
    /// final frame whenever the spilled frame count is known, eliminating extra EOF loops.
    pub fn pop_next(&mut self) -> Result<ReplayPopOutcome, String> {
        loop {
            let Some(front) = self.segments.front_mut() else {
                return Ok(ReplayPopOutcome::Exhausted);
            };
            match front {
                ReplaySegment::Mem(q) => {
                    if let Some(frame) = q.pop_front() {
                        if q.is_empty() {
                            self.segments.pop_front();
                        }
                        return Ok(ReplayPopOutcome::Frame(frame));
                    }
                    self.segments.pop_front();
                }
                ReplaySegment::Spill(spill) => match spill.read_next_frame() {
                    Ok(Some(frame)) => {
                        if spill.is_known_exhausted() {
                            self.segments.pop_front();
                        }
                        return Ok(ReplayPopOutcome::Frame(frame));
                    }
                    Ok(None) => {
                        self.segments.pop_front();
                    }
                    Err(err) => {
                        self.segments.pop_front();
                        return Err(err);
                    }
                },
                ReplaySegment::MergedJournals(stream) => match stream.next_frame() {
                    Ok(ReplayPopOutcome::Frame(frame)) => {
                        if stream.is_exhausted() {
                            self.segments.pop_front();
                        }
                        return Ok(ReplayPopOutcome::Frame(frame));
                    }
                    Ok(ReplayPopOutcome::Exhausted) => {
                        self.segments.pop_front();
                    }
                    Err(err) => {
                        self.segments.pop_front();
                        return Err(err);
                    }
                },
            }
        }
    }

    pub fn pop_front(&mut self) -> Result<Option<orbit_shim::ShimFrame>, String> {
        match self.pop_next()? {
            ReplayPopOutcome::Frame(frame) => Ok(Some(frame)),
            ReplayPopOutcome::Exhausted => Ok(None),
        }
    }

    pub fn clear(&mut self) {
        self.segments.clear();
    }
}

/// Bounded-RAM fail-closed FIFO buffer of shim frames (`StdoutLine`, `StderrLine`, matching RPC
/// responses, etc.) received while turn attribution is `Unknown` (R25-01 / R26-01 / R26-02 /
/// R26-03 / R27-01 / R27-03 / R27-04).
/// - Retains strictly at most `MAX_MEM_FRAMES` (512) frames in RAM (`mem_len() <= 512`), both
///   during buffering and across `drain_into_replay` handoff (`R27-04`).
/// - In production (`for_session_config`), persists EVERY unconfirmed frame starting from Frame #1
///   to a deterministic `0600` journal keyed by `(agent_id, shim_generation_id)` so an abrupt OS
///   daemon exit NEVER loses leading frames after the shim's 256-frame ring wraps (`R27-01`), and
///   clean child exit while `Unknown` preserves frames + RPC identity on disk (`R27-03`).
/// - Exposes [`Self::oldest_seq`] so callers strictly freeze continuous SQLite cursor commits below
///   the earliest unattributed frame across `stderr` and all subsequent sequenced frames.
/// - Any disk spill I/O failure or disk cap violation returns `Err(...)` so callers fail closed
///   without advancing `confirmed_shim_cursor` or publishing truncated final messages.
#[derive(Debug)]
pub struct PendingAttributionBuffer {
    spill_dir: PathBuf,
    journal_cfg: Option<AttributionJournalConfig>,
    max_mem_frames: usize,
    max_spill_bytes: u64,
    frames: VecDeque<orbit_shim::ShimFrame>,
    spill: Option<AttributionSpillFile>,
    oldest_seq: Option<u64>,
    latest_seq: Option<u64>,
    last_unknown_check: Option<std::time::Instant>,
}

impl Default for PendingAttributionBuffer {
    fn default() -> Self {
        Self::with_limits(
            std::env::temp_dir(),
            Self::MAX_MEM_FRAMES,
            Self::DEFAULT_MAX_SPILL_BYTES,
        )
    }
}

impl PendingAttributionBuffer {
    pub const MAX_MEM_FRAMES: usize = 512;
    pub const DEFAULT_MAX_SPILL_BYTES: u64 = 64 * 1024 * 1024;
    const UNKNOWN_REQUERY_MIN_INTERVAL: std::time::Duration = std::time::Duration::from_millis(25);

    /// Constructs a production buffer backed by a deterministic cross-process attribution journal
    /// keyed by `(agent_id, shim_generation_id)` whenever configured by `orbit-daemon`, falling
    /// back cleanly to a socket-adjacent spill buffer in standalone provider unit tests (R27-01 /
    /// R27-03).
    pub fn for_session_config(
        cfg: &SessionLaunchConfig,
        shim: &orbit_shim::ShimClient,
        is_reattached: bool,
    ) -> Self {
        let use_fallback_fresh = !is_reattached
            && cfg.reattach_existing_shim
            && cfg
                .persisted_reattach_state
                .fallback_fresh_shim_generation_id
                .is_some();
        let (sgen, prefix_opt) = if use_fallback_fresh {
            (
                cfg.persisted_reattach_state
                    .fallback_fresh_shim_generation_id
                    .clone()
                    .unwrap_or_default(),
                cfg.persisted_reattach_state
                    .fallback_fresh_attribution_journal_prefix
                    .clone(),
            )
        } else {
            (
                cfg.persisted_reattach_state.shim_generation_id.clone(),
                cfg.persisted_reattach_state
                    .attribution_journal_prefix
                    .clone(),
            )
        };
        if let (Some(dir), Some(prefix)) = (
            cfg.persisted_reattach_state.attribution_journal_dir.clone(),
            prefix_opt,
        ) && !prefix.trim().is_empty()
            && !sgen.trim().is_empty()
        {
            return Self::with_persistent_journal(
                AttributionJournalConfig {
                    dir,
                    prefix,
                    agent_id: cfg.agent_id.clone(),
                    shim_generation_id: sgen,
                    shim_instance_id: shim.shim_instance_id().map(ToOwned::to_owned),
                    exit_ledger_path: shim.exit_ledger_path().map(ToOwned::to_owned),
                },
                Self::MAX_MEM_FRAMES,
                Self::DEFAULT_MAX_SPILL_BYTES,
            );
        }
        Self::for_shim_socket(&cfg.shim_socket)
    }

    /// Constructs a buffer whose temporary disk spill (only created if > 512 frames accumulate)
    /// lives alongside `shim_socket` (falling back to `std::env::temp_dir()` if the parent dir is
    /// unavailable).
    pub fn for_shim_socket(shim_socket: &std::path::Path) -> Self {
        let dir = shim_socket
            .parent()
            .filter(|p| p.is_dir())
            .map(std::path::Path::to_path_buf)
            .unwrap_or_else(std::env::temp_dir);
        Self::with_limits(dir, Self::MAX_MEM_FRAMES, Self::DEFAULT_MAX_SPILL_BYTES)
    }

    pub fn with_persistent_journal(
        journal_cfg: AttributionJournalConfig,
        max_mem_frames: usize,
        max_spill_bytes: u64,
    ) -> Self {
        Self {
            spill_dir: journal_cfg.dir.clone(),
            journal_cfg: Some(journal_cfg),
            max_mem_frames: max_mem_frames.max(1),
            max_spill_bytes,
            frames: VecDeque::new(),
            spill: None,
            oldest_seq: None,
            latest_seq: None,
            last_unknown_check: None,
        }
    }

    pub fn with_limits(spill_dir: PathBuf, max_mem_frames: usize, max_spill_bytes: u64) -> Self {
        Self {
            spill_dir,
            journal_cfg: None,
            max_mem_frames: max_mem_frames.max(1),
            max_spill_bytes,
            frames: VecDeque::new(),
            spill: None,
            oldest_seq: None,
            latest_seq: None,
            last_unknown_check: None,
        }
    }

    pub fn note_unknown_check_now(&mut self) {
        self.last_unknown_check = Some(std::time::Instant::now());
    }

    pub fn recently_checked_unknown(&self) -> bool {
        self.last_unknown_check
            .is_some_and(|t| t.elapsed() < Self::UNKNOWN_REQUERY_MIN_INTERVAL)
    }

    pub fn is_empty(&self) -> bool {
        self.frames.is_empty() && self.spill.is_none()
    }

    pub fn mem_len(&self) -> usize {
        self.frames.len()
    }

    pub fn spilled_len(&self) -> usize {
        self.spill.as_ref().map_or(0, |s| s.spilled_count)
    }

    pub fn total_len(&self) -> usize {
        self.mem_len().saturating_add(self.spilled_len())
    }

    pub fn oldest_seq(&self) -> Option<u64> {
        self.oldest_seq
    }

    pub fn latest_seq(&self) -> Option<u64> {
        self.latest_seq
    }

    pub fn spill_path(&self) -> Option<&std::path::Path> {
        self.spill.as_ref().map(|s| s.path.as_path())
    }

    /// Appends `frame` in strict FIFO order without ever discarding buffered frames.
    /// - Keeps strictly at most `max_mem_frames` (512) frames resident in RAM.
    /// - When a deterministic persistent journal is configured (`R27-01` / `R27-03`), writes and
    ///   flushes EVERY frame from Frame #1 to the OS file descriptor so sudden OS process exit or
    ///   clean child exit never loses leading frames.
    pub fn push_frame(&mut self, frame: orbit_shim::ShimFrame) -> Result<(), String> {
        let was_empty = self.is_empty();
        let seq = frame.seq();
        if let Some(ref jcfg) = self.journal_cfg {
            let can_cache_in_ram = self.frames.len() < self.max_mem_frames
                && self.spill.as_ref().is_none_or(|s| s.spilled_count == 0);
            if let Some(spill) = self.spill.as_mut() {
                spill.append_frame(&frame, self.max_spill_bytes, can_cache_in_ram)?;
            } else {
                self.spill = Some(AttributionSpillFile::create_persistent_journal(
                    jcfg,
                    seq.unwrap_or(0),
                    &frame,
                    self.max_spill_bytes,
                    can_cache_in_ram,
                )?);
            }
            if can_cache_in_ram {
                self.frames.push_back(frame);
            }
        } else if self.spill.is_none() && self.frames.len() < self.max_mem_frames {
            self.frames.push_back(frame);
        } else {
            if self.spill.is_none() {
                self.spill = Some(AttributionSpillFile::create_temp_in(&self.spill_dir)?);
            }
            if let Some(spill) = self.spill.as_mut() {
                spill.append_frame(&frame, self.max_spill_bytes, false)?;
            }
        }
        if let Some(s) = seq {
            self.oldest_seq = Some(match self.oldest_seq {
                Some(cur) => cur.min(s),
                None => s,
            });
            self.latest_seq = Some(match self.latest_seq {
                Some(cur) => cur.max(s),
                None => s,
            });
        }
        if was_empty {
            self.note_unknown_check_now();
        }
        Ok(())
    }

    /// Convenience wrapper for deferring a raw `ShimFrame::StdoutLine`.
    pub fn push_stdout(&mut self, seq: Option<u64>, line: String) -> Result<(), String> {
        self.push_frame(orbit_shim::ShimFrame::StdoutLine { line, seq })
    }

    /// Durably preserves all pending frames + `UncertainPromptTracker` bindings on disk when the
    /// peer exits cleanly or the shim UDS closes while attribution is still `Unknown` (R27-03).
    /// Returns `Err` and retains `self.frames` / `self.spill` intact if writing exit preservation
    /// fails so callers never silently lose pending attribution metadata.
    pub fn try_preserve_on_exit(
        &mut self,
        uncertain: &UncertainPromptTracker,
        exit_code: Option<i32>,
    ) -> Result<(), String> {
        if self.is_empty() {
            return Ok(());
        }
        if let Some(spill) = self.spill.as_mut() {
            let meta = PreservedExitMetadata {
                exit_code,
                uncertain_prompts: uncertain.snapshot_entries(),
                oldest_seq: self.oldest_seq,
                latest_seq: self.latest_seq,
            };
            // Always retain the journal file on disk even if appending the exit trailer fails.
            spill.unlink_on_drop = false;
            spill.append_exit_preserved(meta)?;
        }
        self.frames.clear();
        self.spill = None;
        self.oldest_seq = None;
        self.latest_seq = None;
        self.last_unknown_check = None;
        Ok(())
    }

    /// Durably preserves all pending frames + `UncertainPromptTracker` bindings on disk when the
    /// peer exits cleanly or the shim UDS closes while attribution is still `Unknown` (R27-03).
    /// Logs a warning and retains `self.frames` / `self.spill` if writing exit metadata fails.
    pub fn preserve_on_exit(&mut self, uncertain: &UncertainPromptTracker, exit_code: Option<i32>) {
        if let Err(err) = self.try_preserve_on_exit(uncertain, exit_code) {
            tracing::warn!(
                error = %err,
                oldest_seq = ?self.oldest_seq,
                latest_seq = ?self.latest_seq,
                "failed to append exit-preserved metadata to attribution journal; retaining pending buffer"
            );
        }
    }

    /// Transfers all buffered frames (in-memory head + optional ordered disk spill tail) plus an
    /// optional `trailing` frame into `replay` while strictly preserving exact FIFO order AND the
    /// hard `replay.mem_len() <= max_mem_frames` (512) RAM budget (R27-04)!
    pub fn drain_into_replay(
        &mut self,
        replay: &mut ReplaySpillQueue,
        trailing: Option<orbit_shim::ShimFrame>,
    ) -> Result<(), String> {
        // R27-04: Account for `trailing` under the SAME `max_mem_frames` (512) budget BEFORE
        // moving `self.frames` + `self.spill` into `replay`, so `512 + tail` and `513 + tail`
        // NEVER push `replay.mem_len()` to 513!
        if let Some(frame) = trailing {
            self.push_frame(frame)?;
        }

        let mut mem = std::mem::take(&mut self.frames);
        let spill_opt = self.spill.take();
        self.oldest_seq = None;
        self.latest_seq = None;
        self.last_unknown_check = None;

        let avail_ram = self.max_mem_frames.saturating_sub(replay.mem_len());
        if let Some(mut spill) = spill_opt {
            if spill.journal_envelope {
                if mem.len() <= avail_ram {
                    if !mem.is_empty() {
                        replay.segments.push_back(ReplaySegment::Mem(mem));
                    }
                    if spill.spilled_count > 0 {
                        spill.finish_for_read(false)?;
                        replay.segments.push_back(ReplaySegment::Spill(spill));
                    }
                } else {
                    // `replay` already holds resident frames; stream the entire journal from frame #1
                    // directly off disk with 0 extra RAM!
                    drop(mem);
                    spill.finish_for_read(true)?;
                    replay.segments.push_back(ReplaySegment::Spill(spill));
                }
            } else {
                if mem.len() <= avail_ram {
                    if !mem.is_empty() {
                        replay.segments.push_back(ReplaySegment::Mem(mem));
                    }
                    if spill.spilled_count > 0 {
                        spill.finish_for_read(false)?;
                        replay.segments.push_back(ReplaySegment::Spill(spill));
                    }
                } else {
                    // Keep exact `avail_ram` prefix in RAM and spill the remainder before `spill`.
                    let keep_mem: VecDeque<orbit_shim::ShimFrame> =
                        mem.drain(..avail_ram).collect();
                    if !keep_mem.is_empty() {
                        replay.segments.push_back(ReplaySegment::Mem(keep_mem));
                    }
                    if !mem.is_empty() {
                        let mut mid_spill = AttributionSpillFile::create_temp_in(&self.spill_dir)?;
                        for f in mem {
                            mid_spill.append_frame(&f, self.max_spill_bytes, false)?;
                        }
                        mid_spill.finish_for_read(false)?;
                        replay.segments.push_back(ReplaySegment::Spill(mid_spill));
                    }
                    if spill.spilled_count > 0 {
                        spill.finish_for_read(false)?;
                        replay.segments.push_back(ReplaySegment::Spill(spill));
                    }
                }
            }
        } else if !mem.is_empty() {
            if mem.len() <= avail_ram {
                replay.segments.push_back(ReplaySegment::Mem(mem));
            } else {
                let keep_mem: VecDeque<orbit_shim::ShimFrame> = mem.drain(..avail_ram).collect();
                if !keep_mem.is_empty() {
                    replay.segments.push_back(ReplaySegment::Mem(keep_mem));
                }
                if !mem.is_empty() {
                    let mut extra_spill = AttributionSpillFile::create_temp_in(&self.spill_dir)?;
                    for f in mem {
                        extra_spill.append_frame(&f, self.max_spill_bytes, false)?;
                    }
                    extra_spill.finish_for_read(false)?;
                    replay.segments.push_back(ReplaySegment::Spill(extra_spill));
                }
            }
        }
        Ok(())
    }

    pub fn clear(&mut self) {
        self.frames.clear();
        self.spill = None;
        self.oldest_seq = None;
        self.latest_seq = None;
        self.last_unknown_check = None;
    }

    #[cfg(test)]
    pub(super) fn simulate_closed_spill_writer_for_test(&mut self) {
        if let Some(spill) = self.spill.as_mut() {
            spill.writer = None;
        }
    }
}

/// Outcome of re-checking a non-empty [`PendingAttributionBuffer`] against the surviving shim
/// ledger when a new frame arrives or the 250ms wake timer fires (R25-01).
#[derive(Debug, Clone)]
pub enum PendingBufferCheck {
    /// Ledger is still `Unknown`; keep deferring frames fail-closed without mutating prior turn A
    /// or advancing `confirmed_shim_cursor`.
    StillUnknownDefer,
    /// Ledger resolved (`Delivered`, `InFlight`, or `Failed` purged); drain buffered frames (and
    /// any newly arrived frame) through `ready_replay_frames` in exact FIFO order.
    FlushAndReplay {
        /// Set ONLY when `Delivered` had no `dispatched_after_seq` boundary so the front uncertain
        /// prompt must be promoted before replaying buffered frames.
        promote_without_seq: Option<UncertainPromptDispatch>,
    },
}

/// Burst-coalesced variant of [`check_pending_attribution_buffer`] used on incoming frames while
/// [`PendingAttributionBuffer`] is non-empty (R26-03): skips redundant UDS `QueryWriteStatus`
/// round-trips within 25 ms of an `Unknown` response so 600–2,000+ frame bursts ingest into
/// RAM + disk spill in milliseconds instead of performing one synchronous query per chunk, while
/// `ConfirmUncertainPrompt`, the 250 ms wake timer, and any frame arriving >= 25 ms later always
/// re-query immediately.
pub async fn check_pending_attribution_buffer_throttled(
    uncertain_prompts: &mut UncertainPromptTracker,
    pending_buf: &mut PendingAttributionBuffer,
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
) -> PendingBufferCheck {
    if pending_buf.recently_checked_unknown()
        && uncertain_prompts.front_confirmed_after_seq().is_none()
    {
        return PendingBufferCheck::StillUnknownDefer;
    }
    let outcome = check_pending_attribution_buffer(uncertain_prompts, shim_socket, shim).await;
    if matches!(outcome, PendingBufferCheck::StillUnknownDefer) {
        pending_buf.note_unknown_check_now();
    }
    outcome
}

/// Evaluates whether a non-empty [`PendingAttributionBuffer`] can now be flushed and replayed in
/// exact FIFO order against the surviving shim's write ledger (R25-01).
pub async fn check_pending_attribution_buffer(
    uncertain_prompts: &mut UncertainPromptTracker,
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
) -> PendingBufferCheck {
    loop {
        let Some((front_tid, front_mid)) = uncertain_prompts
            .peek_front_new_turn()
            .map(|u| (u.turn_id.clone(), u.message_id.clone()))
        else {
            return PendingBufferCheck::FlushAndReplay {
                promote_without_seq: None,
            };
        };
        if uncertain_prompts.front_confirmed_after_seq().is_some() {
            return PendingBufferCheck::FlushAndReplay {
                promote_without_seq: None,
            };
        }
        let state =
            query_uncertain_prompt_ledger_state(shim_socket, shim, front_mid.as_deref()).await;
        match state {
            UncertainPromptLedgerState::Unknown => return PendingBufferCheck::StillUnknownDefer,
            UncertainPromptLedgerState::Failed(_) => {
                let _ = uncertain_prompts.take_front_new_turn();
                continue;
            }
            UncertainPromptLedgerState::InFlight => {
                return PendingBufferCheck::FlushAndReplay {
                    promote_without_seq: None,
                };
            }
            UncertainPromptLedgerState::Delivered {
                dispatched_after_seq: Some(dseq),
            } => {
                uncertain_prompts.mark_confirmed_delivered(
                    &front_tid,
                    front_mid.as_deref().unwrap_or(""),
                    dseq,
                );
                return PendingBufferCheck::FlushAndReplay {
                    promote_without_seq: None,
                };
            }
            UncertainPromptLedgerState::Delivered {
                dispatched_after_seq: None,
            } => {
                let u = uncertain_prompts.take_front_new_turn();
                return PendingBufferCheck::FlushAndReplay {
                    promote_without_seq: u,
                };
            }
        }
    }
}

/// Outcome of `DriverCommand::ConfirmUncertainPrompt` when honoring the exact
/// `dispatched_after_seq` frame boundary (R25-02).
#[derive(Debug, Clone)]
pub enum ConfirmUncertainOutcome {
    /// Entry was not present in `UncertainPromptTracker` (already promoted or never uncertain).
    NotFound,
    /// All pre-D frames `<= dispatched_after_seq` have already been consumed -> promote D now.
    PromoteNow(UncertainPromptDispatch),
    /// Pre-D frames `<= dispatched_after_seq` have NOT yet been consumed (`last_seen_frame_seq < dseq`):
    /// keep D in `UncertainPromptTracker` tagged with `confirmed_after_seq = dseq` so frames
    /// `<= dseq` continue attributing to prior turn A and frames `> dseq` promote D.
    DeferUntilAfterSeq(u64),
}

/// Authoritative shim-ledger status for a timed-out (`WriteAckTimedOut`) prompt in
/// [`UncertainPromptTracker`] (R24-01 / R24-02 / R25-01).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UncertainPromptLedgerState {
    /// Surviving shim confirmed `child_stdin.write_all + flush` completed with frame boundary
    /// `dispatched_after_seq`.
    Delivered { dispatched_after_seq: Option<u64> },
    /// Surviving shim reports the prompt write is still blocked/queued in `child_stdin`.
    InFlight,
    /// Surviving shim confirmed the prompt write failed (e.g. `BrokenPipe`); peer never received it.
    Failed(String),
    /// Ledger could not be queried authoritatively (pre-R22 shim or transient socket error).
    Unknown,
}

/// Queries the surviving shim's non-blocking `WriteIdempotencyLedger` for `message_id` (R24-01 /
/// R24-02 / R25-01). Prefers in-band queries over the ALREADY-ATTACHED live `ShimClient` UDS so
/// temporarily moving/unlinking the socket file on disk NEVER breaks ledger attribution!
pub async fn query_uncertain_prompt_ledger_state(
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
    message_id: Option<&str>,
) -> UncertainPromptLedgerState {
    let Some(mid) = message_id.map(str::trim).filter(|s| !s.is_empty()) else {
        return UncertainPromptLedgerState::Unknown;
    };
    if !shim.supports_write_idempotency() {
        return UncertainPromptLedgerState::Unknown;
    }
    let key = mid.to_string();
    let res_opt = match shim
        .query_write_status_in_band(
            std::slice::from_ref(&key),
            std::time::Duration::from_millis(500),
        )
        .await
    {
        Ok(res) if res.supported => Some(res),
        _ => {
            if shim_socket.exists() {
                orbit_shim::ShimClient::query_write_status(shim_socket, std::slice::from_ref(&key))
                    .await
                    .ok()
                    .filter(|r| r.supported)
            } else {
                None
            }
        }
    };
    let Some(res) = res_opt else {
        return UncertainPromptLedgerState::Unknown;
    };
    match res
        .entries
        .into_iter()
        .find(|e| e.idempotency_key == key)
        .map(|e| e.status)
    {
        Some(orbit_shim::ShimWriteStatus::Delivered {
            dispatched_after_seq,
            ..
        }) => UncertainPromptLedgerState::Delivered {
            dispatched_after_seq,
        },
        // Once the terminator is in progress, a fast reply can already be readable.
        // Hold unbound frames until the write settles instead of assigning them to the prior turn.
        Some(orbit_shim::ShimWriteStatus::InFlight {
            terminator_started: true,
            ..
        }) => UncertainPromptLedgerState::Unknown,
        Some(orbit_shim::ShimWriteStatus::InFlight { .. }) => UncertainPromptLedgerState::InFlight,
        Some(orbit_shim::ShimWriteStatus::Failed { error }) => {
            UncertainPromptLedgerState::Failed(error)
        }
        Some(orbit_shim::ShimWriteStatus::Unknown | orbit_shim::ShimWriteStatus::NotDelivered)
        | None => UncertainPromptLedgerState::Unknown,
    }
}

/// Resolves the front uncertain prompt against the surviving shim's authoritative write ledger
/// before handling a frame WITHOUT an explicit provider RPC ID (R24-02 / R25-01 / R25-02). Purges
/// any confirmed `Failed` entries, respects any cached `confirmed_after_seq` boundary, promotes
/// strictly when `frame_seq > dispatched_after_seq`, and returns `DeferAttribution` when status is
/// `Unknown` so callers hold the frame fail-closed without mutating prior turn A or advancing
/// `confirmed_shim_cursor`.
pub async fn resolve_uncertain_prompt_for_frame(
    uncertain_prompts: &mut UncertainPromptTracker,
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
    frame_seq: Option<u64>,
) -> UncertainFrameResolution {
    loop {
        let Some(front) = uncertain_prompts.peek_front_new_turn() else {
            return UncertainFrameResolution::AttributeToPriorTurn;
        };
        if let Some(dseq) = uncertain_prompts.front_confirmed_after_seq() {
            if frame_seq.is_some_and(|fseq| fseq <= dseq) {
                return UncertainFrameResolution::AttributeToPriorTurn;
            }
            return match uncertain_prompts.take_front_new_turn() {
                Some(u) => UncertainFrameResolution::Promote(u),
                None => UncertainFrameResolution::AttributeToPriorTurn,
            };
        }
        let front_mid = front.message_id.clone();
        let state =
            query_uncertain_prompt_ledger_state(shim_socket, shim, front_mid.as_deref()).await;
        if matches!(state, UncertainPromptLedgerState::Failed(_)) {
            let _ = uncertain_prompts.take_front_new_turn();
            continue;
        }
        return uncertain_prompts.try_resolve_front_new_turn_for_frame(&state, frame_seq);
    }
}

/// Resolves `DriverCommand::ConfirmUncertainPrompt` while strictly respecting the
/// `dispatched_after_seq` frame boundary (R25-02): if `last_seen_frame_seq < dispatched_after_seq`,
/// records the confirmed boundary on `uncertain_prompts` WITHOUT prematurely switching `active_turn_id`
/// so delayed pre-D frames (`<= dispatched_after_seq`) still attribute to prior turn A!
#[allow(clippy::too_many_arguments)]
pub async fn resolve_confirm_uncertain_prompt(
    uncertain_prompts: &mut UncertainPromptTracker,
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
    turn_id: &str,
    message_id: &str,
    dispatched_after_seq: Option<u64>,
    last_seen_frame_seq: u64,
) -> ConfirmUncertainOutcome {
    let Some((entry_tid, entry_mid, is_mid_turn_inject)) = uncertain_prompts
        .peek_by_turn_or_message_id(turn_id, message_id)
        .map(|u| {
            (
                u.turn_id.clone(),
                u.message_id.clone(),
                u.is_mid_turn_inject,
            )
        })
    else {
        return ConfirmUncertainOutcome::NotFound;
    };
    if is_mid_turn_inject {
        return match uncertain_prompts.take_by_turn_or_message_id(turn_id, message_id) {
            Some(u) => ConfirmUncertainOutcome::PromoteNow(u),
            None => ConfirmUncertainOutcome::NotFound,
        };
    }
    let effective_after_seq = match dispatched_after_seq
        .or_else(|| uncertain_prompts.confirmed_after_seq_for(&entry_tid))
    {
        Some(seq) => Some(seq),
        None => {
            match query_uncertain_prompt_ledger_state(
                shim_socket,
                shim,
                entry_mid.as_deref().or(Some(message_id)),
            )
            .await
            {
                UncertainPromptLedgerState::Delivered {
                    dispatched_after_seq: queried_seq,
                } => queried_seq,
                _ => None,
            }
        }
    };
    if let Some(dseq) = effective_after_seq
        && last_seen_frame_seq < dseq
    {
        uncertain_prompts.mark_confirmed_delivered(&entry_tid, message_id, dseq);
        return ConfirmUncertainOutcome::DeferUntilAfterSeq(dseq);
    }
    match uncertain_prompts.take_by_turn_or_message_id(turn_id, message_id) {
        Some(u) => ConfirmUncertainOutcome::PromoteNow(u),
        None => ConfirmUncertainOutcome::NotFound,
    }
}

/// Resolution outcome when a new prompt `E` (distinct `message_id`) arrives while
/// [`UncertainPromptTracker`] holds an unresolved prompt `D` (R24-01).
#[derive(Debug, Clone)]
pub enum UncertainPreSendResolution {
    /// All prior uncertain entries were confirmed `Failed` and purged (or none existed); `E` may
    /// proceed normally on the idle path.
    Clear,
    /// Front uncertain prompt `D` was confirmed `Delivered` on `child_stdin` -> promote `D` to the
    /// active turn and queue `E` strictly behind `D`.
    PromoteDeliveredAndQueue(UncertainPromptDispatch),
    /// Front uncertain prompt `D` is still `InFlight` (or `Unknown`) -> keep `D` in
    /// `UncertainPromptTracker` and queue `E` strictly behind `D` without writing `E` to stdin!
    StillInFlightQueueBehind { blocking_turn_id: String },
}

/// Resolves any front uncertain prompt `D` against the surviving shim's authoritative write ledger
/// when a DIFFERENT prompt `E` arrives (or when the queued-behind-uncertain wake timer fires)
/// (R24-01 / R24-02 / R25-02).
///
/// Only eagerly promotes `D` when `D` is `Delivered` AND every pre-D frame has already been
/// consumed (`dispatched_after_seq.is_none_or(|dseq| last_seen_frame_seq >= dseq)`); if earlier
/// frames `<= dispatched_after_seq` are still unread in `shim.rx`, keeps `D` pending and queues
/// `E` behind `D` so those unread frames stay strictly attributed to the prior turn A!
pub async fn resolve_uncertain_prompt_for_new_send(
    uncertain_prompts: &mut UncertainPromptTracker,
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
    last_seen_frame_seq: u64,
) -> UncertainPreSendResolution {
    loop {
        let Some((front_tid, front_mid)) = uncertain_prompts
            .peek_front_new_turn()
            .map(|u| (u.turn_id.clone(), u.message_id.clone()))
        else {
            return UncertainPreSendResolution::Clear;
        };
        if let Some(dseq) = uncertain_prompts.front_confirmed_after_seq() {
            if last_seen_frame_seq < dseq {
                return UncertainPreSendResolution::StillInFlightQueueBehind {
                    blocking_turn_id: front_tid,
                };
            }
            if let Some(u) = uncertain_prompts.take_front_new_turn() {
                return UncertainPreSendResolution::PromoteDeliveredAndQueue(u);
            }
            return UncertainPreSendResolution::Clear;
        }
        let state =
            query_uncertain_prompt_ledger_state(shim_socket, shim, front_mid.as_deref()).await;
        match state {
            UncertainPromptLedgerState::Failed(_) => {
                let _ = uncertain_prompts.take_front_new_turn();
                continue;
            }
            UncertainPromptLedgerState::Delivered {
                dispatched_after_seq,
            } => {
                if let Some(dseq) = dispatched_after_seq
                    && last_seen_frame_seq < dseq
                {
                    uncertain_prompts.mark_confirmed_delivered(
                        &front_tid,
                        front_mid.as_deref().unwrap_or(""),
                        dseq,
                    );
                    return UncertainPreSendResolution::StillInFlightQueueBehind {
                        blocking_turn_id: front_tid,
                    };
                }
                if let Some(u) = uncertain_prompts.take_front_new_turn() {
                    return UncertainPreSendResolution::PromoteDeliveredAndQueue(u);
                }
                return UncertainPreSendResolution::Clear;
            }
            UncertainPromptLedgerState::InFlight | UncertainPromptLedgerState::Unknown => {
                return UncertainPreSendResolution::StillInFlightQueueBehind {
                    blocking_turn_id: front_tid,
                };
            }
        }
    }
}
