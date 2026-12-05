//! SQLite (WAL mode) persistence engine for Orbit Daemon and Multi-Host Client Replica Cache.
//!
//! Replaces Paseo's scattered JSON files with ACID event-sourced timelines and `< 1ms` cursor catch-up.

pub mod artifacts;
pub mod goals;
pub mod guardian;
pub mod im_channels;
pub mod memory;
pub mod orchestration;
pub mod permission_rules;
pub mod push;
pub mod search;
mod secrets;
pub mod side_question;
pub mod timers;
pub mod triggers;
pub mod usage;
pub mod workflows;
pub mod workspace_sync;
pub use artifacts::{
    MAX_ARTIFACT_CONTENT_BYTES, MAX_ARTIFACT_ID_LEN, MAX_ARTIFACT_REVISIONS, UpsertArtifactInput,
    validate_artifact_id,
};
pub use im_channels::StoredImChannel;
pub use orchestration::*;
pub use permission_rules::{
    PathResolutionError, canonicalize_project_cwd, resolve_path_preserving_symlinks,
};
pub use push::{StoredPushDevice, StoredPushPreferences};
pub use search::{
    DaemonMessageSearchHit, FtsBackfillProgress, MessageSearchHit, build_fts5_match_query,
};
pub use side_question::{
    MAX_ENTRIES_PER_SIDE_THREAD, SIDE_QUESTION_RETENTION_MS, UpsertSideQuestionThreadInput,
};
pub use triggers::{
    DEFAULT_RECENT_DELIVERIES_LIMIT, StoredEventTrigger, UpsertEventTriggerParams,
    mask_trigger_secret,
};
pub use usage::{
    AgentContextTelemetry, QUOTA_SAMPLES_RETENTION_MS, QuotaSampleRecord, USAGE_LEDGER_RETENTION_MS,
};
pub use workspace_sync::{
    AgentContextSnippet, DEFAULT_BOARD_GOAL_PLACEHOLDER, LABEL_HANDLE_ALIASES,
    ResetWorkspaceBoardOutcome, SemanticIdentityOptions, board_has_substantive_content,
    build_clean_board_markdown, extract_goal_section_from_board, upsert_board_markdown_section,
};

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Mutex;

use chrono::{DateTime, Utc};
use orbit_protocol::{
    AgentStatus, AgentSummary, BackgroundTaskInfo, PromptBadge, ProviderKind, QueuedPromptView,
    ReasoningEffort, SessionMode, TerminalSummary, TimelineEvent, TimelineOutlinePrompt,
    TimelinePayload, ToolCallDetail, ToolCallStatus, WorkspaceClusterSuggestion,
    WorkspaceSetupStatus, WorkspaceSummary,
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};

pub(crate) const WORKSPACE_SELECT_COLS: &str =
    "workspace_id, title, cwd, git_branch, is_worktree, updated_at,
    source_cwd, base_ref, parent_workspace_id, archived_at, background, setup_status,
    mission_goal, project_root, board_revision, title_locked, auto_clustered, is_curated";

pub(crate) const AGENT_SELECT_COLS: &str =
    "agent_id, workspace_id, cwd, title, provider_json, model, mode_json,
    status_json, parent_agent_id, latest_seq, created_at, updated_at, effort_json,
    parent_host_id, archived_at, background, auto_archive, profile_id, labels_json,
    attention_state, last_activity_at, timeline_epoch, read_seq, is_pinned, pinned_order,
    handle, cluster_suggestion_json, task_summary, forked_from_agent_id, forked_at_seq, fast_mode, acp_agent_id, last_human_prompt_at";

/// Atomic result of [`OrbitStore::clone_timeline_events_up_to`], computed inside the same
/// `IMMEDIATE` transaction as the copy so callers avoid TOCTOU races.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClonedTimelineOutcome {
    pub new_latest_seq: u64,
    pub copied_count: usize,
    pub cloned_full_tail: bool,
    pub effective_source_seq: Option<u64>,
}

/// Atomic outcome of [`OrbitStore::commit_plan_approval_atomic`], executed inside a single
/// `IMMEDIATE` transaction keyed by `(agent_id, request_id)`.
#[derive(Debug, Clone)]
#[allow(clippy::large_enum_variant)]
pub enum PlanApprovalCommitOutcome {
    Committed {
        pre_updated: Option<AgentSummary>,
        resolved_event: TimelineEvent,
        post_updated: Option<AgentSummary>,
    },
    AlreadyCommitted,
    Conflict(String),
}

/// Extra host configuration metadata persisted alongside `StoredHostProfile`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct StoredHostMeta {
    #[serde(default)]
    pub custom_name: Option<String>,
    #[serde(default)]
    pub ssh_alias: Option<String>,
    #[serde(default)]
    pub route_mode: Option<String>,
    #[serde(default)]
    pub remote_daemon_port: Option<u16>,
    #[serde(default)]
    pub custom_direct_endpoint: Option<String>,
    #[serde(default)]
    pub pairing_secret_updated_at_ms: i64,
    /// Peer `host_id`s able to bridge to this host (e.g. for LAN-isolated nodes).
    #[serde(default)]
    pub bridge_host_ids: Vec<String>,
}

fn default_true() -> bool {
    true
}

/// Persisted remote/local host profile stored in the client's local SQLite replica.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StoredHostProfile {
    pub host_id: String,
    pub display_name: String,
    pub daemon_pubkey_b64: String,
    pub direct_endpoints: Vec<String>,
    pub relay_url: Option<String>,
    #[serde(default)]
    pub pairing_secret: String,
    #[serde(default = "default_true")]
    pub mesh_participate: bool,
    #[serde(default)]
    pub meta: StoredHostMeta,
}

/// Persisted multi-directory Project (`1 primary cwd + 0..N extra_dirs`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StoredClientProject {
    pub project_id: String,
    pub host_id: String,
    pub name: String,
    pub directories: Vec<String>,
    pub updated_at_ms: i64,
}

/// Persisted per-thread client UI state (`seen_seq`, pinned status & ordering).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientThreadPref {
    pub host_id: String,
    pub agent_id: String,
    pub seen_seq: u64,
    pub is_pinned: bool,
    pub pinned_order: i64,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone)]
pub struct RewoundTimeline {
    pub agent: AgentSummary,
    pub events: Vec<TimelineEvent>,
    pub restored_prompt: Option<String>,
}

/// Full daemon-persisted queued follow-up prompt (including full wire prompt for offline drain).
#[derive(Debug, Clone)]
pub struct StoredQueuedPrompt {
    pub queue_id: String,
    pub agent_id: String,
    pub sort_order: i64,
    pub wire_prompt: String,
    pub display_prompt: String,
    pub badges: Vec<PromptBadge>,
    pub created_at: DateTime<Utc>,
}

/// Result of an atomic protective queued-prompt commit (`commit_protective_queued_prompt_atomic`).
#[derive(Debug, Clone)]
pub enum ProtectiveQueueCommitOutcome {
    QueueItemMissing,
    DuplicatePrompt,
    Committed(Box<TimelineEvent>),
}

/// Parameters for `OrbitStore::commit_protective_queued_prompt_atomic`.
#[derive(Debug, Clone)]
pub struct ProtectiveQueueCommitRequest<'a> {
    pub agent_id: &'a str,
    pub queue_id: &'a str,
    pub turn_id: &'a str,
    pub message_id: &'a str,
    pub visible_text: &'a str,
    pub badges: Vec<PromptBadge>,
    pub tree_oid: Option<&'a str>,
}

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

/// Persisted two-phase prompt dispatch record in `pending_prompt_dispatches` (R6-01 / R6-02 / R8-01).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredPendingPromptDispatch {
    pub agent_id: String,
    pub message_id: String,
    pub queue_id: Option<String>,
    pub turn_id: String,
    pub visible_text: String,
    pub badges: Vec<PromptBadge>,
    pub tree_oid: Option<String>,
    pub state: String,
    /// Surviving shim generation token active when Phase A prepared this intent, so live retry
    /// reconciliation (`R17-03`) only probes the exact same shim generation.
    pub shim_generation_id: String,
    /// Physical `shim_instance_id` of the surviving shim process active when Phase A prepared this
    /// intent, so a freshly spawned shim process can NEVER use its empty ledger to cancel this row
    /// (`R27-03`).
    pub shim_instance_id: String,
    /// Consumer-confirmed shim cursor sequence at the moment Phase A prepared this intent, used
    /// with `AttachAck.evicted_through_seq` to distinguish provably unsent vs truncated (R17-02).
    pub prepared_at_shim_seq: u64,
    /// `true` when this row already existed prior to the current Phase A claim; `false` when
    /// freshly inserted by the current call (R7-03 / R8-01).
    pub already_existed: bool,
}

impl StoredPendingPromptDispatch {
    /// Returns true ONLY when durable post-send delivery evidence (`'delivered'` or legacy
    /// post-send `'sent'`) was persisted after Phase B receiver acknowledgment succeeded. Pre-send
    /// states (`'prepared'` and legacy dev-build `'pending'` / `'dispatched'`) return `false` so
    /// recovery NEVER commits a visible `UserPrompt` without delivery proof (R8-01 / N8-01 / R10-01).
    pub fn is_delivered(&self) -> bool {
        matches!(self.state.as_str(), "delivered" | "sent")
    }
}

pub const REPLAY_CHECKPOINT_STATE_REPLAYING: &str = "replaying";
pub const REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP: &str = "completed_pending_cleanup";

/// Persisted outbound JSON-RPC binding scoped strictly to `(agent_id, shim_generation_id,
/// shim_instance_id, rpc_key)` (`R34-01`). Retained throughout active turn execution and while
/// any unrecovered frame gap covers the turn/generation, and pruned once `confirmed_shim_cursor`
/// advances past `resolved_at_shim_seq`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredShimRpcBinding {
    pub agent_id: String,
    pub shim_generation_id: String,
    pub shim_instance_id: String,
    pub rpc_key: String,
    pub rpc_id_num: i64,
    /// `"prompt"` or `"control"`.
    pub kind: String,
    pub turn_id: String,
    pub method: String,
    pub resolved_at_shim_seq: u64,
}

/// Persisted durable control-operation sub-item scoped by `(op_id, sub_index)` and bound to a
/// physical shim RPC (`R37-01` / `R37-02`). Enables caller-independent settlement and cross-restart
/// reconciliation by `op_id` whenever a control RPC completes (or fails) after caller timeout.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredShimControlOperationItem {
    pub op_id: String,
    pub sub_index: i64,
    pub agent_id: String,
    pub shim_generation_id: String,
    pub shim_instance_id: String,
    pub rpc_key: String,
    pub rpc_id_num: i64,
    pub method: String,
    /// `"mode"` | `"model"` | `"effort"` | `"fast_mode"` | `"config_option"`.
    pub target_field: String,
    /// Serialized target value (JSON for `mode`/`effort`, raw string for `model`, `"true"`/`"false"` for `fast_mode`).
    pub target_value: String,
    /// Complete wire request JSON line stamped with the reserved monotonic request ID so a
    /// restarted daemon can resume still-`reserved` batch steps deterministically (`R38-03`).
    #[serde(default)]
    pub request_payload: String,
    /// `"reserved"` | `"dispatched"` | `"applied"` | `"rejected"` | `"write_failed"` | `"cancelled"`.
    pub status: String,
    pub error_message: String,
    pub resolved_at_shim_seq: u64,
}

/// Input specification for one sub-item in an atomic runtime control operation batch (`R38-01`/`R38-03`).
#[derive(Debug, Clone, Copy)]
pub struct ControlOpBatchItem<'a> {
    /// `"prompt"` | `"control"` | `"control_pi"` | `"control_claude"`.
    pub kind: &'a str,
    pub turn_id: &'a str,
    pub method: &'a str,
    pub target_field: &'a str,
    pub target_value: &'a str,
    /// JSON object template without `"id"` / `"request_id"`, stamped atomically with the reserved
    /// monotonic ID inside the same `IMMEDIATE` transaction.
    pub wire_template_json: &'a str,
}

/// Atomic settlement outcome returned by [`OrbitStore::settle_shim_control_op_item`] (`R38-02`/`R38-03`/`R38-04`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlOpSettleOutcome {
    pub item: StoredShimControlOperationItem,
    /// `true` iff `status == "applied"` AND this item was NOT superseded by a strictly newer
    /// applied operation (`rpc_id_num > item.rpc_id_num`) for the same `(agent_id, target_field)`.
    pub applied_to_agent: bool,
    /// When `status == "applied"`, the next still-`reserved` sub-item of the same `op_id` ready
    /// for deduplicated continuation across both online execution and cold reattach (`R38-03`).
    pub next_reserved_item: Option<StoredShimControlOperationItem>,
}

/// Canonical error-message prefix applied when a pre-reserved control sub-item is atomically
/// cancelled before physical dispatch because a strictly newer control operation on the same
/// `(agent_id, shim_generation_id, shim_instance_id, target_field)` is already `'dispatched'` or
/// `'applied'` (`R39-01`).
pub const CONTROL_OP_SUPERSEDED_PREFIX: &str = "superseded by newer control operation ";

/// Atomic pre-dispatch claim result returned by
/// [`OrbitStore::claim_shim_control_op_item_for_dispatch`] (`R39-01` / `R39-02`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ControlOpDispatchClaim {
    /// Atomically claimed for physical dispatch to `shim.stdin`.
    Claimed,
    /// Item was not in a claimable state (already settled or already dispatched).
    NotClaimable,
    /// Atomically cancelled inside the SAME `IMMEDIATE` transaction because a strictly newer
    /// operation on the same field already entered physical dispatch or applied (`R39-01`).
    Superseded {
        newer_op_id: String,
        reason: String,
        next_reserved_item: Option<Box<StoredShimControlOperationItem>>,
    },
}

/// Durable `0600` peer-confirmed control settlement handoff record persisted strictly alongside
/// `<db_path>.control-settlement.jsonl` whenever a real peer control response (`applied` or
/// `rejected`) fails its SQLite settlement transaction (`R39-04`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DurableControlSettlementRecord {
    pub version: u32,
    pub agent_id: String,
    pub shim_generation_id: String,
    pub shim_instance_id: String,
    pub op_id: String,
    pub sub_index: i64,
    pub rpc_key: String,
    pub frame_seq: u64,
    pub target_field: String,
    pub target_value: String,
    pub status: String,
    pub error_message: String,
}

/// Fail-closed inspection result of all `R39-04` / `R40-05` DB-bound control settlement handoff
/// files (`<db_path>.control-settlement.jsonl` plus any `.spill-*.jsonl` overflow files).
/// When `had_io_error == true`, callers MUST pause dead-instance `write_failed` cleanup so an
/// unreadable handoff file can NEVER cause a false terminal failure or overwrite.
#[derive(Debug, Clone, Default)]
pub struct ControlHandoffInspection {
    pub records: Vec<DurableControlSettlementRecord>,
    pub had_io_error: bool,
}

/// Replay summary returned by [`OrbitStore::replay_control_settlement_handoff_report`] (`R40-05`).
#[derive(Debug, Clone, Default)]
pub struct ControlHandoffReplayReport {
    pub settled_count: usize,
    pub updated_agents: Vec<String>,
    pub had_io_error: bool,
}

/// Computes the canonical aggregate status across all sub-items of a runtime control operation
/// (`R38-03` / `R38-05`).
pub fn compute_control_op_aggregate_status(
    items: &[StoredShimControlOperationItem],
) -> &'static str {
    if items.is_empty() {
        return "not_found";
    }
    if items.iter().any(|i| i.status == "dispatched") {
        return "dispatched";
    }
    if items.iter().any(|i| i.status == "reserved") {
        return "reserved";
    }
    if items.iter().all(|i| i.status == "applied") {
        return "applied";
    }
    if items.iter().any(|i| i.status == "applied") {
        return "partially_applied";
    }
    if items.iter().any(|i| i.status == "rejected") {
        return "rejected";
    }
    if items.iter().any(|i| i.status == "write_failed") {
        return "write_failed";
    }
    "cancelled"
}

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

/// Durable provider-deferred prompt persisted in `driver_deferred_prompts` when a driver accepts
/// a busy `Steer`/`Queue`/`Interrupt` prompt into its internal in-memory queue (`pending_human_steers`,
/// `pending_prompts`, or `pending_interrupt_replacement`) before the upstream peer has received it.
/// Cleared strictly when `DriverEvent::TurnActivated` confirms actual peer delivery (R15-01).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredDriverDeferredPrompt {
    pub agent_id: String,
    pub message_id: String,
    pub turn_id: String,
    /// `"interrupt_replacement"` | `"human_steer"` | `"queue"`
    pub priority_kind: String,
    pub prompt_text: String,
    pub origin_json: String,
    pub behavior_json: String,
    pub message_ids: Vec<String>,
    pub seq_order: i64,
    pub created_at: String,
}

/// Durable persisted pending permission gate and provider-side RPC routing metadata surviving
/// daemon cold restarts & `AliveButBusy` transient outages (R20-03).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredPendingPermissionRequest {
    pub agent_id: String,
    pub request_id: String,
    pub shim_generation_id: String,
    pub source_shim_seq: u64,
    pub turn_id: Option<String>,
    pub provider_rpc_id_json: String,
    pub provider_routing_json: String,
    pub summary_json: String,
    pub created_at: String,
}

/// Durably persisted terminal identity for a resolved permission request within a live shim
/// generation so lagged-cursor replays NEVER mint a second UUID or reopen a pending gate (R21-03).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredResolvedPermissionRequest {
    pub agent_id: String,
    pub request_id: String,
    pub shim_generation_id: String,
    pub source_shim_seq: u64,
    pub turn_id: Option<String>,
    pub provider_rpc_id_json: String,
    pub decision: String,
    pub resolved_at: String,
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

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error("sqlite error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("json serialization error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid argument: {0}")]
    InvalidArgument(String),
    #[error("store mutex poisoned")]
    LockPoisoned,
}

impl StoreError {
    /// Returns `true` when this error is a transient SQLite lock/busy contention error.
    pub fn is_busy(&self) -> bool {
        match self {
            Self::Sqlite(rusqlite::Error::SqliteFailure(err, _)) => matches!(
                err.code,
                rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked
            ),
            Self::Sqlite(err) => {
                let msg = err.to_string().to_ascii_lowercase();
                msg.contains("database is locked") || msg.contains("database table is locked")
            }
            _ => false,
        }
    }
}

pub mod audit_chain;

#[derive(Debug)]
pub struct PendingOutboxEntry {
    pub id: i64,
    pub host_id: String,
    pub payload_json: String,
    pub created_at_ms: i64,
    pub attempts: u32,
    pub last_error: Option<String>,
}

impl OrbitStore {
    pub fn enqueue_pending_outbox(
        &self,
        host_id: &str,
        payload_json: &str,
    ) -> Result<i64, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let count: i64 = tx.query_row(
            "SELECT COUNT(*) FROM client_pending_outbox WHERE host_id=?1",
            [host_id],
            |row| row.get(0),
        )?;
        if count >= 100 {
            return Err(StoreError::InvalidArgument(
                "host outbox is full (100 pending messages)".into(),
            ));
        }
        let stored = self
            .secrets
            .seal(&format!("outbox/{host_id}"), payload_json)?;
        tx.execute("INSERT INTO client_pending_outbox(host_id,payload_json,created_at_ms) VALUES(?1,?2,?3)",params![host_id,stored,Utc::now().timestamp_millis()])?;
        let id = tx.last_insert_rowid();
        tx.commit()?;
        Ok(id)
    }

    pub fn has_pending_outbox(&self, host_id: &str) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        Ok(conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM client_pending_outbox WHERE host_id=?1)",
            [host_id],
            |r| r.get(0),
        )?)
    }

    pub fn list_pending_outbox(
        &self,
        host_id: &str,
    ) -> Result<Vec<PendingOutboxEntry>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare("SELECT id,payload_json,created_at_ms,attempts,last_error FROM client_pending_outbox WHERE host_id=?1 ORDER BY id")?;
        let mut rows = stmt.query([host_id])?;
        let mut entries = Vec::new();
        while let Some(row) = rows.next()? {
            entries.push(PendingOutboxEntry {
                id: row.get(0)?,
                host_id: host_id.to_owned(),
                payload_json: self
                    .secrets
                    .open(&format!("outbox/{host_id}"), &row.get::<_, String>(1)?)?,
                created_at_ms: row.get(2)?,
                attempts: row.get(3)?,
                last_error: row.get(4)?,
            });
        }
        Ok(entries)
    }

    pub fn remove_pending_outbox(&self, id: i64) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute("DELETE FROM client_pending_outbox WHERE id=?1", [id])?;
        Ok(())
    }

    pub fn mark_outbox_attempt(&self, id: i64, err: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE client_pending_outbox SET attempts=attempts+1,last_error=?2 WHERE id=?1",
            params![id, err],
        )?;
        Ok(())
    }

    pub fn prune_stale_outbox(&self, max_age_ms: i64) -> Result<usize, StoreError> {
        if max_age_ms < 0 {
            return Err(StoreError::InvalidArgument(
                "negative outbox retention".into(),
            ));
        }
        let cutoff = Utc::now().timestamp_millis().saturating_sub(max_age_ms);
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        Ok(conn.execute(
            "DELETE FROM client_pending_outbox WHERE created_at_ms < ?1",
            [cutoff],
        )?)
    }

    pub fn cloud_dirty_revision(&self) -> Result<Option<i64>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        Ok(conn.query_row("SELECT updated_at_ms FROM client_kv WHERE key='cloud_sync_dirty' AND value_json='true'", [], |r|r.get(0)).optional()?)
    }

    /// Clear only the exact generation that was included in a successful sync.
    pub fn clear_cloud_dirty_revision(&self, revision: i64) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute("UPDATE client_kv SET value_json='false' WHERE key='cloud_sync_dirty' AND updated_at_ms=?1",[revision])?;
        Ok(())
    }
}

fn install_cloud_dirty_triggers(conn: &Connection) -> Result<(), StoreError> {
    for table in [
        "client_hosts",
        "client_thread_prefs",
        "client_projects",
        "client_kv",
    ] {
        for event in ["INSERT", "UPDATE", "DELETE"] {
            let row = if event == "DELETE" { "OLD" } else { "NEW" };
            let filter = if table == "client_kv" {
                format!(
                    "WHEN {row}.key IN ('cloud_sync_prefs_v1','client_ui_prefs_v2','project_order','primary_router_selection','cloud_sync_fleet_network_v1')"
                )
            } else {
                String::new()
            };
            // Always recreate `client_kv` triggers so upgraded SQLite databases immediately pick up
            // newly tracked keys (such as `client_ui_prefs_v2`).
            let drop_stmt = if table == "client_kv" {
                format!("DROP TRIGGER IF EXISTS dirty_{table}_{event}; ")
            } else {
                String::new()
            };
            conn.execute_batch(&format!(
                "{drop_stmt}CREATE TRIGGER IF NOT EXISTS dirty_{table}_{event}
                AFTER {event} ON {table} {filter} BEGIN
                INSERT INTO client_kv(key,value_json,updated_at_ms) VALUES('cloud_sync_dirty','true',CAST(strftime('%s','now') AS INTEGER)*1000)
                ON CONFLICT(key) DO UPDATE SET value_json='true', updated_at_ms=MAX(updated_at_ms+1,excluded.updated_at_ms);
                END;"
            ))?;
        }
    }
    Ok(())
}

pub struct OrbitStore {
    audit_identity: std::sync::OnceLock<(String, ed25519_dalek::SigningKey)>,
    conn: Mutex<Connection>,
    secrets: secrets::SecretEnvelope,
    db_path: Option<std::path::PathBuf>,
    control_handoff_io_lock: Mutex<()>,
}

#[cfg(unix)]
fn is_under_orbit_home(dir: &Path) -> bool {
    if let Ok(explicit) = std::env::var("ORBIT_HOME") {
        let trimmed = explicit.trim();
        if !trimmed.is_empty() && dir.starts_with(Path::new(trimmed)) {
            return true;
        }
    }
    if let Some(home) = std::env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(std::path::PathBuf::from)
        && dir.starts_with(home.join(".orbit"))
    {
        return true;
    }
    dir.file_name().is_some_and(|n| n == ".orbit")
}

#[cfg(unix)]
fn harden_sqlite_parent_and_precreate(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        std::fs::create_dir_all(parent)?;
        if is_under_orbit_home(parent) {
            std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))?;
        }
    }
    if !path.exists() {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true).mode(0o600);
        match opts.open(path) {
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e),
        }
    }
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
}

#[cfg(unix)]
fn harden_sqlite_db_and_sidecars(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;

    let perms = std::fs::Permissions::from_mode(0o600);
    if path.exists() {
        std::fs::set_permissions(path, perms.clone())?;
    }
    for suffix in ["-wal", "-shm"] {
        let mut sidecar = path.as_os_str().to_os_string();
        sidecar.push(suffix);
        let sidecar_path = std::path::PathBuf::from(sidecar);
        if sidecar_path.exists() {
            std::fs::set_permissions(&sidecar_path, perms.clone())?;
        }
    }
    Ok(())
}

impl OrbitStore {
    pub fn open(path: impl AsRef<Path>) -> Result<Self, StoreError> {
        Self::open_with_master_key(path, None)
    }

    pub fn open_with_master_key(
        path: impl AsRef<Path>,
        key: Option<[u8; 32]>,
    ) -> Result<Self, StoreError> {
        let path = path.as_ref();
        #[cfg(unix)]
        harden_sqlite_parent_and_precreate(path)?;
        let conn = Connection::open(path)?;
        let store = Self::init_connection(conn, key, Some(path.to_path_buf()))?;
        #[cfg(unix)]
        harden_sqlite_db_and_sidecars(path)?;
        Ok(store)
    }

    pub fn open_in_memory() -> Result<Self, StoreError> {
        let conn = Connection::open_in_memory()?;
        Self::init_connection(conn, None, None)
    }

    /// Returns the filesystem path of the backing SQLite database, or `None` for in-memory stores.
    pub fn db_path(&self) -> Option<&Path> {
        self.db_path.as_deref()
    }

    fn init_connection(
        mut conn: Connection,
        key: Option<[u8; 32]>,
        db_path: Option<std::path::PathBuf>,
    ) -> Result<Self, StoreError> {
        conn.busy_timeout(std::time::Duration::from_millis(4000))?;
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA secure_delete = ON;
            PRAGMA foreign_keys = ON;
            PRAGMA wal_autocheckpoint = 1000;
            PRAGMA journal_size_limit = 16777216;
            PRAGMA cache_size = -16000;
            PRAGMA temp_store = MEMORY;

            CREATE TABLE IF NOT EXISTS client_pending_outbox (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                host_id TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                created_at_ms INTEGER NOT NULL,
                attempts INTEGER NOT NULL DEFAULT 0,
                last_error TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_outbox_host_id ON client_pending_outbox(host_id,id);
            CREATE TABLE IF NOT EXISTS workspaces (
                workspace_id TEXT PRIMARY KEY,
                title        TEXT NOT NULL,
                cwd          TEXT NOT NULL,
                git_branch   TEXT,
                is_worktree  INTEGER NOT NULL DEFAULT 0,
                updated_at   TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS agents (
                agent_id        TEXT PRIMARY KEY,
                workspace_id    TEXT NOT NULL REFERENCES workspaces(workspace_id) ON DELETE CASCADE,
                cwd             TEXT NOT NULL,
                title           TEXT NOT NULL,
                provider_json   TEXT NOT NULL,
                model           TEXT,
                effort_json     TEXT,
                mode_json       TEXT NOT NULL,
                status_json     TEXT NOT NULL,
                parent_agent_id TEXT,
                persistence_ref TEXT,
                latest_seq      INTEGER NOT NULL DEFAULT 0,
                timeline_epoch  INTEGER NOT NULL DEFAULT 0,
                created_at      TEXT NOT NULL,
                updated_at      TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS timeline_events (
                seq                   INTEGER PRIMARY KEY AUTOINCREMENT,
                epoch                 INTEGER NOT NULL,
                agent_id              TEXT NOT NULL REFERENCES agents(agent_id) ON DELETE CASCADE,
                turn_id               TEXT,
                timestamp             TEXT NOT NULL,
                payload_json          TEXT NOT NULL,
                event_type            TEXT,
                coalesce_key          TEXT,
                source_shim_seq       INTEGER NOT NULL DEFAULT 0,
                source_shim_gen       TEXT NOT NULL DEFAULT '',
                first_source_shim_seq INTEGER NOT NULL DEFAULT 0
            );

            CREATE INDEX IF NOT EXISTS idx_timeline_agent_seq
                ON timeline_events(agent_id, seq);

            CREATE TABLE IF NOT EXISTS turn_checkpoints (
                agent_id   TEXT NOT NULL REFERENCES agents(agent_id) ON DELETE CASCADE,
                prompt_seq INTEGER NOT NULL,
                turn_id    TEXT,
                tree_oid   TEXT NOT NULL,
                created_at TEXT NOT NULL,
                PRIMARY KEY (agent_id, prompt_seq)
            );

            CREATE TABLE IF NOT EXISTS terminals (
                terminal_id TEXT PRIMARY KEY,
                cwd         TEXT NOT NULL,
                title       TEXT NOT NULL,
                cols        INTEGER NOT NULL,
                rows        INTEGER NOT NULL,
                created_at  TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS client_hosts (
                host_id               TEXT PRIMARY KEY,
                display_name          TEXT NOT NULL,
                daemon_pubkey_b64     TEXT NOT NULL,
                direct_endpoints_json TEXT NOT NULL,
                relay_url             TEXT,
                pairing_secret        TEXT NOT NULL DEFAULT '',
                mesh_participate      INTEGER NOT NULL DEFAULT 1,
                meta_json             TEXT,
                updated_at            TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS client_projects (
                project_id       TEXT PRIMARY KEY,
                host_id          TEXT NOT NULL,
                name             TEXT NOT NULL,
                directories_json TEXT NOT NULL,
                updated_at_ms    INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS client_replica_workspaces (
                host_id      TEXT NOT NULL,
                workspace_id TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (host_id, workspace_id)
            );

            CREATE TABLE IF NOT EXISTS client_replica_agents (
                host_id      TEXT NOT NULL,
                agent_id     TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (host_id, agent_id)
            );

            CREATE TABLE IF NOT EXISTS client_replica_events (
                agent_id     TEXT NOT NULL,
                seq          INTEGER NOT NULL,
                epoch        INTEGER NOT NULL,
                turn_id      TEXT,
                timestamp    TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                event_type   TEXT,
                coalesce_key TEXT,
                PRIMARY KEY (agent_id, seq)
            );

            CREATE TABLE IF NOT EXISTS client_replica_cursors (
                agent_id       TEXT PRIMARY KEY,
                contiguous_seq INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS client_thread_prefs (
                host_id       TEXT NOT NULL,
                agent_id      TEXT NOT NULL,
                seen_seq      INTEGER NOT NULL DEFAULT 0,
                is_pinned     INTEGER NOT NULL DEFAULT 0,
                pinned_order  INTEGER NOT NULL DEFAULT 0,
                updated_at_ms INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (host_id, agent_id)
            );

            CREATE TABLE IF NOT EXISTS agent_queued_prompts (
                queue_id       TEXT PRIMARY KEY,
                agent_id       TEXT NOT NULL,
                sort_order     INTEGER NOT NULL,
                wire_prompt    TEXT NOT NULL,
                display_prompt TEXT NOT NULL,
                badges_json    TEXT NOT NULL DEFAULT '[]',
                created_at     TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_agent_queued_prompts_agent
                ON agent_queued_prompts (agent_id, sort_order);

            CREATE TABLE IF NOT EXISTS composer_drafts (
                draft_key     TEXT PRIMARY KEY,
                draft_json    TEXT NOT NULL,
                updated_at_ms INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS pending_prompt_dispatches (
                agent_id             TEXT NOT NULL,
                message_id           TEXT NOT NULL,
                queue_id             TEXT,
                turn_id              TEXT NOT NULL,
                visible_text         TEXT NOT NULL,
                badges_json          TEXT NOT NULL DEFAULT '[]',
                tree_oid             TEXT,
                state                TEXT NOT NULL DEFAULT 'pending',
                created_at           TEXT NOT NULL,
                shim_generation_id   TEXT NOT NULL DEFAULT '',
                shim_instance_id     TEXT NOT NULL DEFAULT '',
                prepared_at_shim_seq INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (agent_id, message_id)
            );

            CREATE TABLE IF NOT EXISTS pending_turn_replay_checkpoints (
                agent_id              TEXT NOT NULL,
                message_id            TEXT NOT NULL,
                turn_id               TEXT NOT NULL,
                committed_spill_count INTEGER NOT NULL DEFAULT 0,
                committed_byte_offset INTEGER NOT NULL DEFAULT 0,
                required_spill_count  INTEGER NOT NULL DEFAULT 0,
                state                 TEXT NOT NULL DEFAULT 'replaying',
                PRIMARY KEY (agent_id, message_id)
            );

            CREATE TABLE IF NOT EXISTS pending_turn_replay_tail (
                agent_id        TEXT NOT NULL,
                message_id      TEXT NOT NULL,
                spill_index     INTEGER NOT NULL,
                seq             INTEGER NOT NULL,
                expected_gen    INTEGER NOT NULL,
                payload_json    TEXT NOT NULL,
                source_shim_seq INTEGER NOT NULL DEFAULT 0,
                source_shim_gen TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (agent_id, message_id, spill_index)
            );

            CREATE TABLE IF NOT EXISTS driver_deferred_prompts (
                agent_id         TEXT NOT NULL,
                message_id       TEXT NOT NULL,
                turn_id          TEXT NOT NULL,
                priority_kind    TEXT NOT NULL,
                prompt_text      TEXT NOT NULL,
                origin_json      TEXT NOT NULL DEFAULT '\"human\"',
                behavior_json    TEXT NOT NULL DEFAULT '\"steer\"',
                message_ids_json TEXT NOT NULL DEFAULT '[]',
                state            TEXT NOT NULL DEFAULT 'queued',
                seq_order        INTEGER NOT NULL,
                created_at       TEXT NOT NULL,
                PRIMARY KEY (agent_id, message_id)
            );

            CREATE INDEX IF NOT EXISTS idx_driver_deferred_prompts_agent
                ON driver_deferred_prompts (agent_id, state, seq_order);

            CREATE TABLE IF NOT EXISTS pending_permission_requests (
                agent_id              TEXT NOT NULL,
                request_id            TEXT NOT NULL,
                shim_generation_id    TEXT NOT NULL DEFAULT '',
                source_shim_seq       INTEGER NOT NULL DEFAULT 0,
                turn_id               TEXT,
                provider_rpc_id_json  TEXT NOT NULL DEFAULT 'null',
                provider_routing_json TEXT NOT NULL DEFAULT '{}',
                summary_json          TEXT NOT NULL,
                created_at            TEXT NOT NULL,
                PRIMARY KEY (agent_id, request_id)
            );

            CREATE INDEX IF NOT EXISTS idx_pending_permission_requests_agent
                ON pending_permission_requests (agent_id, created_at);

            CREATE TABLE IF NOT EXISTS unrecovered_turn_frame_gaps (
                agent_id                    TEXT NOT NULL,
                turn_id                     TEXT NOT NULL,
                shim_generation_id          TEXT NOT NULL DEFAULT '',
                shim_instance_id            TEXT NOT NULL DEFAULT '',
                gap_start_seq               INTEGER NOT NULL,
                gap_end_seq                 INTEGER NOT NULL,
                reason                      TEXT NOT NULL DEFAULT '',
                expected_frame_sha256       TEXT NOT NULL DEFAULT '',
                rejected_frame_sha256       TEXT NOT NULL DEFAULT '',
                reconcile_after_shim_seq    INTEGER NOT NULL DEFAULT 0,
                confirmed_open_segment_json TEXT,
                created_at                  TEXT NOT NULL,
                PRIMARY KEY (agent_id, turn_id, gap_start_seq, gap_end_seq)
            );

            CREATE INDEX IF NOT EXISTS idx_unrecovered_turn_frame_gaps_agent
                ON unrecovered_turn_frame_gaps (agent_id, turn_id);

            CREATE TABLE IF NOT EXISTS resolved_permission_requests (
                agent_id              TEXT NOT NULL,
                request_id            TEXT NOT NULL,
                shim_generation_id    TEXT NOT NULL DEFAULT '',
                source_shim_seq       INTEGER NOT NULL DEFAULT 0,
                turn_id               TEXT,
                provider_rpc_id_json  TEXT NOT NULL DEFAULT 'null',
                decision              TEXT NOT NULL DEFAULT '',
                resolved_at           TEXT NOT NULL,
                PRIMARY KEY (agent_id, request_id)
            );

            CREATE INDEX IF NOT EXISTS idx_resolved_permission_requests_agent_gen
                ON resolved_permission_requests (agent_id, shim_generation_id, source_shim_seq);

            CREATE TABLE IF NOT EXISTS ambiguous_legacy_segments (
                agent_id              TEXT NOT NULL,
                item_id               TEXT NOT NULL,
                turn_id               TEXT,
                confirmed_cursor      INTEGER NOT NULL DEFAULT 0,
                earliest_buffered_seq INTEGER NOT NULL DEFAULT 0,
                created_at            TEXT NOT NULL,
                PRIMARY KEY (agent_id, item_id)
            );

            CREATE TABLE IF NOT EXISTS shim_rpc_bindings (
                agent_id             TEXT NOT NULL,
                shim_generation_id   TEXT NOT NULL,
                shim_instance_id     TEXT NOT NULL DEFAULT '',
                rpc_key              TEXT NOT NULL,
                rpc_id_num           INTEGER NOT NULL DEFAULT 0,
                kind                 TEXT NOT NULL,
                turn_id              TEXT NOT NULL DEFAULT '',
                method               TEXT NOT NULL DEFAULT '',
                resolved_at_shim_seq INTEGER NOT NULL DEFAULT 0,
                created_at           TEXT NOT NULL,
                PRIMARY KEY (agent_id, shim_generation_id, shim_instance_id, rpc_key)
            );

            CREATE INDEX IF NOT EXISTS idx_shim_rpc_bindings_lookup
                ON shim_rpc_bindings (agent_id, shim_generation_id, shim_instance_id, kind);

            CREATE TABLE IF NOT EXISTS shim_rpc_id_watermarks (
                agent_id           TEXT NOT NULL,
                shim_generation_id TEXT NOT NULL,
                shim_instance_id   TEXT NOT NULL DEFAULT '',
                next_rpc_id        INTEGER NOT NULL,
                updated_at         TEXT NOT NULL,
                PRIMARY KEY (agent_id, shim_generation_id, shim_instance_id)
            );

            CREATE TABLE IF NOT EXISTS shim_control_operations (
                op_id                TEXT NOT NULL,
                sub_index            INTEGER NOT NULL DEFAULT 0,
                agent_id             TEXT NOT NULL,
                shim_generation_id   TEXT NOT NULL,
                shim_instance_id     TEXT NOT NULL DEFAULT '',
                rpc_key              TEXT NOT NULL,
                rpc_id_num           INTEGER NOT NULL DEFAULT 0,
                op_seq               INTEGER NOT NULL DEFAULT 0,
                method               TEXT NOT NULL DEFAULT '',
                target_field         TEXT NOT NULL DEFAULT '',
                target_value         TEXT NOT NULL DEFAULT '',
                request_payload      TEXT NOT NULL DEFAULT '',
                status                  TEXT NOT NULL DEFAULT 'reserved',
                error_message           TEXT NOT NULL DEFAULT '',
                resolved_at_shim_seq    INTEGER NOT NULL DEFAULT 0,
                shim_response_reclaimed INTEGER NOT NULL DEFAULT 0,
                created_at              TEXT NOT NULL,
                updated_at              TEXT NOT NULL,
                PRIMARY KEY (op_id, sub_index)
            );

            CREATE TABLE IF NOT EXISTS agent_field_versions (
                agent_id     TEXT NOT NULL,
                field        TEXT NOT NULL,
                version      INTEGER NOT NULL DEFAULT 0,
                updated_at   TEXT NOT NULL,
                source_op_id TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (agent_id, field)
            );

            CREATE INDEX IF NOT EXISTS idx_shim_control_ops_agent_rpc
                ON shim_control_operations (agent_id, shim_generation_id, shim_instance_id, rpc_key);

            CREATE INDEX IF NOT EXISTS idx_shim_control_ops_agent_status
                ON shim_control_operations (agent_id, status);
            ",
        )?;
        // Non-destructive forward-compatible column migrations for pre-existing databases
        let _ = conn.execute(
            "ALTER TABLE pending_turn_replay_checkpoints ADD COLUMN state TEXT NOT NULL DEFAULT 'replaying'",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE pending_turn_replay_checkpoints ADD COLUMN required_spill_count INTEGER NOT NULL DEFAULT 0",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE pending_prompt_dispatches ADD COLUMN shim_generation_id TEXT NOT NULL DEFAULT ''",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE pending_prompt_dispatches ADD COLUMN shim_instance_id TEXT NOT NULL DEFAULT ''",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE pending_prompt_dispatches ADD COLUMN prepared_at_shim_seq INTEGER NOT NULL DEFAULT 0",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE pending_turn_replay_tail ADD COLUMN source_shim_seq INTEGER NOT NULL DEFAULT 0",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE pending_turn_replay_tail ADD COLUMN source_shim_gen TEXT NOT NULL DEFAULT ''",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE shim_control_operations ADD COLUMN op_seq INTEGER NOT NULL DEFAULT 0",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE shim_control_operations ADD COLUMN shim_response_reclaimed INTEGER NOT NULL DEFAULT 0",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE agent_field_versions ADD COLUMN source_op_id TEXT NOT NULL DEFAULT ''",
            [],
        );
        let _ = conn.execute("ALTER TABLE agents ADD COLUMN effort_json TEXT", []);
        let _ = conn.execute(
            "ALTER TABLE agents ADD COLUMN timeline_epoch INTEGER NOT NULL DEFAULT 0",
            [],
        );
        let _ = conn.execute("ALTER TABLE client_hosts ADD COLUMN meta_json TEXT", []);
        let _ = conn.execute("ALTER TABLE timeline_events ADD COLUMN event_type TEXT", []);
        let _ = conn.execute(
            "ALTER TABLE timeline_events ADD COLUMN coalesce_key TEXT",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE client_replica_events ADD COLUMN event_type TEXT",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE client_replica_events ADD COLUMN coalesce_key TEXT",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE client_replica_cursors ADD COLUMN has_older INTEGER NOT NULL DEFAULT 0",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE unrecovered_turn_frame_gaps ADD COLUMN expected_frame_sha256 TEXT NOT NULL DEFAULT ''",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE unrecovered_turn_frame_gaps ADD COLUMN rejected_frame_sha256 TEXT NOT NULL DEFAULT ''",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE unrecovered_turn_frame_gaps ADD COLUMN reconcile_after_shim_seq INTEGER NOT NULL DEFAULT 0",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE unrecovered_turn_frame_gaps ADD COLUMN confirmed_open_segment_json TEXT",
            [],
        );
        // R31-01 / R31-03: Backfill legacy pre-R30 conflict gap rows whose `reason` already
        // encodes `journal_sha256=` / `live_sha256=` into structured columns, and strip any stale
        // authoritative digest accidentally left inside `rejected_frame_sha256`.
        let legacy_gap_rows: Vec<(String, String, i64, i64, String, String, String)> = conn
            .prepare(
                "SELECT agent_id, turn_id, gap_start_seq, gap_end_seq, reason,
                        COALESCE(expected_frame_sha256, ''),
                        COALESCE(rejected_frame_sha256, '')
                 FROM unrecovered_turn_frame_gaps
                 WHERE (COALESCE(expected_frame_sha256, '') = '' AND COALESCE(rejected_frame_sha256, '') = '' AND LOWER(reason) LIKE '%conflict%')
                    OR (COALESCE(expected_frame_sha256, '') != '' AND COALESCE(rejected_frame_sha256, '') != '')",
            )
            .ok()
            .and_then(|mut s| {
                s.query_map([], |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                })
                .ok()
                .map(|rows| rows.flatten().collect())
            })
            .unwrap_or_default();
        for (ag_id, t_id, gs, ge, reason, cur_exp, cur_rej) in legacy_gap_rows {
            let (new_exp, new_rej) = if cur_exp.trim().is_empty() && cur_rej.trim().is_empty() {
                let (p_exp, p_rej) =
                    StoredTurnFrameGap::parse_legacy_conflict_digests_from_reason(&reason);
                (p_exp.unwrap_or_default(), p_rej.unwrap_or_default())
            } else {
                let cleaned = Self::filter_out_authoritative_digest(&cur_rej, cur_exp.trim());
                (cur_exp.clone(), cleaned)
            };
            if new_exp != cur_exp || new_rej != cur_rej {
                let _ = conn.execute(
                    "UPDATE unrecovered_turn_frame_gaps
                     SET expected_frame_sha256 = ?1, rejected_frame_sha256 = ?2
                     WHERE agent_id = ?3 AND turn_id = ?4 AND gap_start_seq = ?5 AND gap_end_seq = ?6",
                    params![new_exp, new_rej, ag_id, t_id, gs, ge],
                );
            }
        }
        // One-time schema v2 migration: self-heal legacy pre-v0.2.4 client replica caches once
        let user_ver: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap_or(0);
        if user_ver < 2 {
            let _ = conn.execute(
                "DELETE FROM client_replica_events
                 WHERE agent_id IN (
                     SELECT DISTINCT agent_id FROM client_replica_events
                     WHERE payload_json LIKE '%\"agy_msg_default\"%'
                        OR payload_json LIKE '%\"agy_thought_default\"%'
                 )",
                [],
            );
            let _ = conn.execute_batch("PRAGMA user_version = 2;");
        }
        orchestration::migrate_orchestration_schema(&conn)?;
        workspace_sync::migrate_sync_and_mission_schema(&conn)?;
        let post_orch_ver: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap_or(0);
        if post_orch_ver < 4 {
            conn.execute_batch(
                "
                BEGIN IMMEDIATE;

                UPDATE timeline_events
                SET event_type = json_extract(payload_json, '$.type'),
                    coalesce_key = CASE
                        WHEN json_extract(payload_json, '$.type') IN ('assistant_message', 'assistant_thinking')
                             AND COALESCE(json_extract(payload_json, '$.item_id'), '') != ''
                            THEN 'item_id:' || json_extract(payload_json, '$.item_id')
                        WHEN json_extract(payload_json, '$.type') = 'tool_call'
                             AND COALESCE(json_extract(payload_json, '$.call_id'), '') != ''
                            THEN 'call_id:' || json_extract(payload_json, '$.call_id')
                        ELSE NULL
                    END
                WHERE event_type IS NULL AND json_valid(payload_json);

                UPDATE client_replica_events
                SET event_type = json_extract(payload_json, '$.type'),
                    coalesce_key = CASE
                        WHEN json_extract(payload_json, '$.type') IN ('assistant_message', 'assistant_thinking')
                             AND COALESCE(json_extract(payload_json, '$.item_id'), '') != ''
                            THEN 'item_id:' || json_extract(payload_json, '$.item_id')
                        WHEN json_extract(payload_json, '$.type') = 'tool_call'
                             AND COALESCE(json_extract(payload_json, '$.call_id'), '') != ''
                            THEN 'call_id:' || json_extract(payload_json, '$.call_id')
                        ELSE NULL
                    END
                WHERE event_type IS NULL AND json_valid(payload_json);

                PRAGMA user_version = 4;

                COMMIT;
                ",
            )?;
        }
        let post_v4_ver: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap_or(0);
        if post_v4_ver < 5 {
            // One-time schema v5 migration: reset only `client_replica_cursors` while preserving
            // all cached `client_replica_events` so previously gapped threads self-heal via a
            // single silent `since_seq = 0` catchup pass without losing 0ms instant open.
            conn.execute_batch(
                "
                BEGIN IMMEDIATE;
                DELETE FROM client_replica_cursors;
                PRAGMA user_version = 5;
                COMMIT;
                ",
            )?;
        }
        conn.execute_batch(
            "
            CREATE INDEX IF NOT EXISTS idx_timeline_agent_type_seq
                ON timeline_events(agent_id, event_type, seq);
            CREATE INDEX IF NOT EXISTS idx_timeline_agent_coalesce_seq
                ON timeline_events(agent_id, coalesce_key, seq);
            CREATE INDEX IF NOT EXISTS idx_replica_agent_type_seq
                ON client_replica_events(agent_id, event_type, seq);
            CREATE INDEX IF NOT EXISTS idx_replica_agent_coalesce_seq
                ON client_replica_events(agent_id, coalesce_key, seq);
            CREATE INDEX IF NOT EXISTS idx_agents_workspace_id
                ON agents(workspace_id);
            CREATE INDEX IF NOT EXISTS idx_agents_parent_agent_id
                ON agents(parent_agent_id);
            CREATE INDEX IF NOT EXISTS idx_workspaces_cwd
                ON workspaces(cwd);
            CREATE INDEX IF NOT EXISTS idx_schedules_status_next_run
                ON schedules(status, next_run_at);
            ",
        )?;
        search::migrate_fts5_schema(&mut conn)?;
        memory::migrate(&conn)?;
        // Idempotent Wave 2 column migrations checked via `PRAGMA table_info` (NO `PRAGMA user_version` bump)
        for (table, col, col_type) in [
            ("agents", "forked_from_agent_id", "TEXT"),
            ("agents", "forked_at_seq", "INTEGER"),
            ("agents", "fast_mode", "INTEGER NOT NULL DEFAULT 0"),
            ("agents", "acp_agent_id", "TEXT"),
            (
                "agents",
                "shim_cursor_generation",
                "TEXT NOT NULL DEFAULT ''",
            ),
            ("agents", "shim_instance_id", "TEXT NOT NULL DEFAULT ''"),
            ("agents", "last_human_prompt_at", "TEXT"),
            ("client_replica_agents", "forked_from_agent_id", "TEXT"),
            ("client_replica_agents", "forked_at_seq", "INTEGER"),
            (
                "client_replica_agents",
                "fast_mode",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            ("client_replica_agents", "acp_agent_id", "TEXT"),
            ("client_replica_agents", "last_human_prompt_at", "TEXT"),
            ("agent_profiles", "fast_mode", "INTEGER NOT NULL DEFAULT 0"),
            ("agent_profiles", "acp_agent_id", "TEXT"),
            ("client_hosts", "pairing_secret", "TEXT NOT NULL DEFAULT ''"),
            (
                "timeline_events",
                "source_shim_seq",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "timeline_events",
                "source_shim_gen",
                "TEXT NOT NULL DEFAULT ''",
            ),
            (
                "timeline_events",
                "first_source_shim_seq",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "shim_control_operations",
                "request_payload",
                "TEXT NOT NULL DEFAULT ''",
            ),
            (
                "client_hosts",
                "mesh_participate",
                "INTEGER NOT NULL DEFAULT 1",
            ),
        ] {
            ensure_table_column(&conn, table, col, col_type)?;
        }
        // Partial index depends on migrated `event_type` and `source_shim_seq` columns on
        // pre-v0.11.17 databases, so it MUST run after column migrations complete.
        conn.execute_batch(
            "
            CREATE INDEX IF NOT EXISTS idx_timeline_events_unseq_open_assistant
                ON timeline_events (agent_id, event_type, source_shim_seq, seq)
                WHERE event_type = 'assistant_message'
                  AND source_shim_seq = 0
                  AND json_extract(payload_json, '$.streaming') = 1;
            ",
        )?;
        // R41-03 / R42-02: Deterministic positive monotonic `op_seq` backfill for upgraded pre-R40
        // databases where legacy rows migrated with `op_seq = 0`. Runs after Wave 2 column
        // migrations so `agents.effort_json` and `agents.fast_mode` are guaranteed present when
        // verifying field provenance.
        let has_legacy_zero_op_seq: bool = conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM shim_control_operations WHERE op_seq <= 0)",
                [],
                |r| r.get::<_, i64>(0),
            )
            .unwrap_or(0)
            != 0;
        if has_legacy_zero_op_seq {
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let legacy_rows: Vec<(String, i64)> = {
                let mut stmt = tx.prepare(
                    "WITH inst_order AS (
                         SELECT agent_id, shim_generation_id, shim_instance_id,
                                MIN(rowid) AS first_inst_rowid
                         FROM shim_control_operations
                         WHERE op_seq <= 0
                         GROUP BY agent_id, shim_generation_id, shim_instance_id
                     )
                     SELECT o.op_id, o.sub_index
                     FROM shim_control_operations o
                     JOIN inst_order io
                       ON o.agent_id = io.agent_id
                      AND o.shim_generation_id = io.shim_generation_id
                      AND o.shim_instance_id = io.shim_instance_id
                     WHERE o.op_seq <= 0
                     ORDER BY io.first_inst_rowid ASC,
                              o.rpc_id_num ASC,
                              o.sub_index ASC,
                              o.rowid ASC",
                )?;
                let mut out = Vec::new();
                let mut rows = stmt.query([])?;
                while let Some(row) = rows.next()? {
                    out.push((row.get::<_, String>(0)?, row.get::<_, i64>(1)?));
                }
                out
            };
            if !legacy_rows.is_empty() {
                let shift = legacy_rows.len() as i64;
                // Snapshot pre-migration `op_seq > 0` applied maxima and existing field versions
                // BEFORE renumbering so provenance decisions are exact.
                let mut pre_pos_applied: HashMap<(String, String), i64> = HashMap::new();
                {
                    let mut stmt = tx.prepare(
                        "SELECT agent_id, target_field, MAX(op_seq)
                         FROM shim_control_operations
                         WHERE op_seq > 0 AND status = 'applied' AND target_field != ''
                         GROUP BY agent_id, target_field",
                    )?;
                    let mut rows = stmt.query([])?;
                    while let Some(row) = rows.next()? {
                        pre_pos_applied.insert(
                            (row.get::<_, String>(0)?, row.get::<_, String>(1)?),
                            row.get::<_, i64>(2)?,
                        );
                    }
                }
                let existing_versions: Vec<(String, String, i64, String, String)> = {
                    let mut stmt = tx.prepare(
                        "SELECT agent_id, field, version, updated_at, source_op_id
                         FROM agent_field_versions
                         WHERE version > 0",
                    )?;
                    let mut out = Vec::new();
                    let mut rows = stmt.query([])?;
                    while let Some(row) = rows.next()? {
                        out.push((
                            row.get::<_, String>(0)?,
                            row.get::<_, String>(1)?,
                            row.get::<_, i64>(2)?,
                            row.get::<_, String>(3)?,
                            row.get::<_, String>(4)?,
                        ));
                    }
                    out
                };

                tx.execute(
                    "UPDATE shim_control_operations SET op_seq = op_seq + ?1 WHERE op_seq > 0",
                    params![shift],
                )?;
                for (idx, (op_id, sub_index)) in legacy_rows.iter().enumerate() {
                    let seq = (idx as i64) + 1;
                    tx.execute(
                        "UPDATE shim_control_operations
                         SET op_seq = ?1
                         WHERE op_id = ?2 AND sub_index = ?3",
                        params![seq, op_id, sub_index],
                    )?;
                }

                struct LegacyAppliedFieldInfo {
                    max_seq: i64,
                    op_ids: std::collections::HashSet<String>,
                    applied_ops: Vec<(String, String, String)>,
                }
                let mut legacy_applied: HashMap<(String, String), LegacyAppliedFieldInfo> =
                    HashMap::new();
                {
                    let mut stmt = tx.prepare(
                        "SELECT agent_id, target_field, op_id, op_seq, target_value, updated_at
                         FROM shim_control_operations
                         WHERE op_seq BETWEEN 1 AND ?1
                           AND status = 'applied'
                           AND target_field != ''
                         ORDER BY op_seq ASC",
                    )?;
                    let mut rows = stmt.query(params![shift])?;
                    while let Some(row) = rows.next()? {
                        let aid: String = row.get(0)?;
                        let field: String = row.get(1)?;
                        let op_id: String = row.get(2)?;
                        let seq: i64 = row.get(3)?;
                        let val: String = row.get(4)?;
                        let upd: String = row.get(5)?;
                        let entry = legacy_applied.entry((aid, field)).or_insert_with(|| {
                            LegacyAppliedFieldInfo {
                                max_seq: seq,
                                op_ids: std::collections::HashSet::new(),
                                applied_ops: Vec::new(),
                            }
                        });
                        entry.op_ids.insert(op_id.clone());
                        if seq >= entry.max_seq {
                            entry.max_seq = seq;
                        }
                        entry.applied_ops.push((op_id, val, upd));
                    }
                }

                for (aid, field, old_ver, ver_updated_at, source_op_id) in existing_versions {
                    let key = (aid.clone(), field.clone());
                    let (new_ver, new_source_op_id) =
                        if let Some(&old_max_pos) = pre_pos_applied.get(&key) {
                            // Case A: Pre-migration positive `op_seq` applied rows exist for this
                            // field; preserve ordering relative to shifted positive ops.
                            (old_ver.max(old_max_pos) + shift, source_op_id)
                        } else if let Some(info) = legacy_applied.get(&key) {
                            // Case B (`R42-02` / `R43-01` / `R44-01`): Legacy applied op(s) exist
                            // for this field. NEVER compare globally allocated `old_ver` against a
                            // single field's applied-row count (writes on other fields or agents
                            // legitimately advance the global sequence). When explicit
                            // `source_op_id` is absent (pre-R42 schema or local write), ONLY map
                            // back to `info.max_seq` when ALL field-scoped provenance witnesses
                            // match simultaneously:
                            //   1. No pre-existing `op_seq > 0` applied op for `(aid, field)`
                            //   2. `old_ver > 0` and an applied legacy op for `(aid, field)` has
                            //      exact RFC3339 timestamp equality `ver_updated_at ==
                            //      op.updated_at` (same transaction that wrote both rows; strictly
                            //      monotonic +1ns per-field transaction timestamps guarantee any
                            //      subsequent local write—including same-value re-selection—or any
                            //      mismatched replay timestamp fails equality!)
                            //   3. `agents.<field>` equals that matched op's `target_value`
                            // Any ambiguity fails safe by preserving `old_ver + shift > shift`.
                            let matched_legacy_op = if !source_op_id.is_empty() {
                                info.op_ids
                                    .contains(&source_op_id)
                                    .then(|| source_op_id.clone())
                            } else if old_ver > 0 && !ver_updated_at.trim().is_empty() {
                                let mut found: Option<String> = None;
                                for (op_id, target_val, op_upd) in info.applied_ops.iter().rev() {
                                    if Self::rfc3339_exact_eq(&ver_updated_at, op_upd)
                                        && Self::agent_current_field_matches_target_tx(
                                            &tx, &aid, &field, target_val,
                                        )?
                                    {
                                        found = Some(op_id.clone());
                                        break;
                                    }
                                }
                                found
                            } else {
                                None
                            };
                            if let Some(matched_op_id) = matched_legacy_op {
                                (info.max_seq, matched_op_id)
                            } else {
                                (old_ver + shift, source_op_id)
                            }
                        } else {
                            // Case C: Pure local write with no applied control ops; shift above
                            // all backfilled legacy rows so older pending ops never regress it.
                            (old_ver + shift, source_op_id)
                        };
                    tx.execute(
                        "UPDATE agent_field_versions
                         SET version = ?1, source_op_id = ?2
                         WHERE agent_id = ?3 AND field = ?4",
                        params![new_ver, new_source_op_id, aid, field],
                    )?;
                }

                let now_str = Utc::now().to_rfc3339();
                let mut applied_maxes: HashMap<(String, String), (i64, String)> = HashMap::new();
                {
                    let mut stmt = tx.prepare(
                        "SELECT agent_id, target_field, op_id, op_seq
                         FROM shim_control_operations
                         WHERE status = 'applied' AND target_field != ''
                         ORDER BY op_seq ASC",
                    )?;
                    let mut rows = stmt.query([])?;
                    while let Some(row) = rows.next()? {
                        let aid: String = row.get(0)?;
                        let field: String = row.get(1)?;
                        let op_id: String = row.get(2)?;
                        let seq: i64 = row.get(3)?;
                        applied_maxes.insert((aid, field), (seq, op_id));
                    }
                }
                for ((aid, field), (max_seq, op_id)) in applied_maxes {
                    Self::advance_agent_field_version_tx(
                        &tx, &aid, &field, max_seq, &now_str, &op_id,
                    )?;
                }
            }
            tx.commit()?;
        }
        backfill_last_human_prompt_at(&mut conn)?;
        artifacts::migrate_artifacts_schema(&conn)?;
        usage::migrate_usage_schema(&conn)?;
        timers::migrate_conditional_timers_schema(&conn)?;
        guardian::migrate_guardian_schema(&conn)?;
        permission_rules::migrate_permission_rules_schema(&conn)?;
        goals::migrate_goals_schema(&conn)?;
        side_question::migrate_side_question_schema(&conn)?;
        triggers::migrate_event_triggers_schema(&conn)?;
        workflows::migrate_workflows_schema(&conn)?;
        im_channels::migrate_im_channels_schema(&conn)?;
        push::migrate_push_schema(&conn)?;
        conn.execute_batch(audit_chain::SCHEMA)?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS spend_budget_alerts(period TEXT PRIMARY KEY)",
        )?;
        let secrets = secrets::SecretEnvelope(key.map(zeroize::Zeroizing::new));
        secrets.initialize(&mut conn)?;
        install_cloud_dirty_triggers(&conn)?;
        Ok(Self {
            audit_identity: Default::default(),
            secrets,
            conn: Mutex::new(conn),
            db_path,
            control_handoff_io_lock: Mutex::new(()),
        })
    }

    pub fn upsert_workspace(&self, ws: &WorkspaceSummary) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let setup_status_str = serde_json::to_string(&ws.setup_status)?
            .trim_matches('"')
            .to_string();
        conn.execute(
            "
            INSERT INTO workspaces (
                workspace_id, title, cwd, git_branch, is_worktree, updated_at,
                source_cwd, base_ref, parent_workspace_id, archived_at, background, setup_status,
                mission_goal, project_root, board_revision, title_locked, auto_clustered, is_curated
            )
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18)
            ON CONFLICT(workspace_id) DO UPDATE SET
                title = excluded.title,
                cwd = excluded.cwd,
                git_branch = excluded.git_branch,
                is_worktree = excluded.is_worktree,
                updated_at = excluded.updated_at,
                source_cwd = COALESCE(excluded.source_cwd, workspaces.source_cwd),
                base_ref = COALESCE(excluded.base_ref, workspaces.base_ref),
                parent_workspace_id = COALESCE(excluded.parent_workspace_id, workspaces.parent_workspace_id),
                archived_at = excluded.archived_at,
                background = excluded.background,
                setup_status = excluded.setup_status,
                mission_goal = COALESCE(excluded.mission_goal, workspaces.mission_goal),
                project_root = COALESCE(excluded.project_root, workspaces.project_root),
                board_revision = MAX(workspaces.board_revision, excluded.board_revision),
                title_locked = excluded.title_locked,
                auto_clustered = excluded.auto_clustered,
                is_curated = excluded.is_curated
            ",
            params![
                ws.workspace_id,
                ws.title,
                ws.cwd,
                ws.git_branch,
                i32::from(ws.is_worktree),
                ws.updated_at.to_rfc3339(),
                ws.source_cwd,
                ws.base_ref,
                ws.parent_workspace_id,
                ws.archived_at.map(|t| t.to_rfc3339()),
                i32::from(ws.background),
                setup_status_str,
                ws.mission_goal,
                ws.project_root,
                ws.board_revision as i64,
                i32::from(ws.title_locked),
                i32::from(ws.auto_clustered),
                i32::from(ws.is_curated),
            ],
        )?;
        Ok(())
    }

    pub fn find_workspace_by_cwd(&self, cwd: &str) -> Result<Option<WorkspaceSummary>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let sql = format!(
            "SELECT {WORKSPACE_SELECT_COLS} FROM workspaces WHERE cwd = ?1 AND archived_at IS NULL LIMIT 1"
        );
        conn.query_row(&sql, params![cwd], map_workspace_row)
            .optional()
            .map_err(Into::into)
    }

    pub fn list_workspaces(&self) -> Result<Vec<WorkspaceSummary>, StoreError> {
        self.list_workspaces_filtered(false, false)
    }

    pub fn upsert_agent(
        &self,
        agent: &AgentSummary,
        persistence_ref: Option<&str>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let provider_json = serde_json::to_string(&agent.provider)?;
        let effort_json = agent
            .effort
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        let mode_json = serde_json::to_string(&agent.mode)?;
        let status_json = serde_json::to_string(&agent.status)?;
        let labels_json = serde_json::to_string(&agent.labels)?;
        let attention_str = serde_json::to_string(&agent.attention)?
            .trim_matches('"')
            .to_string();
        let cluster_suggestion_json = agent
            .cluster_suggestion
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;

        let forked_at_seq_i64 = agent
            .forked_at_seq
            .map(i64::try_from)
            .transpose()
            .map_err(|_| StoreError::InvalidArgument("forked_at_seq exceeds i64".into()))?;

        let existing_human_prompt_at: Option<DateTime<Utc>> = tx
            .query_row(
                "SELECT last_human_prompt_at FROM agents WHERE agent_id = ?1",
                params![agent.agent_id],
                |r| r.get::<_, Option<String>>(0),
            )
            .optional()?
            .flatten()
            .as_deref()
            .and_then(parse_ts_opt);
        let merged_human_prompt_at =
            max_opt_utc(existing_human_prompt_at, agent.last_human_prompt_at);

        tx.execute(
            "
            INSERT INTO agents (
                agent_id, workspace_id, cwd, title, provider_json, model, effort_json,
                mode_json, status_json, parent_agent_id, parent_host_id, persistence_ref,
                latest_seq, timeline_epoch, created_at, updated_at, archived_at, background, auto_archive,
                profile_id, labels_json, attention_state, last_activity_at,
                read_seq, is_pinned, pinned_order, handle, cluster_suggestion_json, task_summary,
                forked_from_agent_id, forked_at_seq, fast_mode, acp_agent_id, last_human_prompt_at
            )
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28, ?29, ?30, ?31, ?32, ?33, ?34)
            ON CONFLICT(agent_id) DO UPDATE SET
                workspace_id = excluded.workspace_id,
                title = excluded.title,
                model = excluded.model,
                effort_json = excluded.effort_json,
                mode_json = excluded.mode_json,
                status_json = excluded.status_json,
                parent_agent_id = excluded.parent_agent_id,
                parent_host_id = excluded.parent_host_id,
                persistence_ref = COALESCE(excluded.persistence_ref, agents.persistence_ref),
                latest_seq = MAX(agents.latest_seq, excluded.latest_seq),
                timeline_epoch = MAX(agents.timeline_epoch, excluded.timeline_epoch),
                updated_at = excluded.updated_at,
                archived_at = excluded.archived_at,
                background = excluded.background,
                auto_archive = excluded.auto_archive,
                profile_id = COALESCE(excluded.profile_id, agents.profile_id),
                labels_json = excluded.labels_json,
                attention_state = excluded.attention_state,
                last_activity_at = COALESCE(excluded.last_activity_at, agents.last_activity_at),
                read_seq = MAX(agents.read_seq, excluded.read_seq),
                is_pinned = excluded.is_pinned,
                pinned_order = excluded.pinned_order,
                handle = COALESCE(excluded.handle, agents.handle),
                cluster_suggestion_json = excluded.cluster_suggestion_json,
                task_summary = COALESCE(excluded.task_summary, agents.task_summary),
                forked_from_agent_id = COALESCE(excluded.forked_from_agent_id, agents.forked_from_agent_id),
                forked_at_seq = COALESCE(excluded.forked_at_seq, agents.forked_at_seq),
                fast_mode = excluded.fast_mode,
                acp_agent_id = COALESCE(excluded.acp_agent_id, agents.acp_agent_id),
                last_human_prompt_at = excluded.last_human_prompt_at
            ",
            params![
                agent.agent_id,
                agent.workspace_id,
                agent.cwd,
                agent.title,
                provider_json,
                agent.model,
                effort_json,
                mode_json,
                status_json,
                agent.parent_agent_id,
                agent.parent_host_id,
                persistence_ref,
                agent.latest_seq as i64,
                agent.timeline_epoch as i64,
                agent.created_at.to_rfc3339(),
                agent.updated_at.to_rfc3339(),
                agent.archived_at.map(|t| t.to_rfc3339()),
                i32::from(agent.background),
                i32::from(agent.auto_archive),
                agent.profile_id,
                labels_json,
                attention_str,
                agent.last_activity_at.map(|t| t.to_rfc3339()),
                agent.read_seq as i64,
                i32::from(agent.is_pinned),
                agent.pinned_order,
                agent.handle,
                cluster_suggestion_json,
                agent.task_summary,
                agent.forked_from_agent_id,
                forked_at_seq_i64,
                i32::from(agent.fast_mode),
                agent.acp_agent_id,
                merged_human_prompt_at.map(|t| t.to_rfc3339()),
            ],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Monotonically advance `agents.last_human_prompt_at` without touching `updated_at` or `last_activity_at`.
    pub fn touch_agent_human_prompt_at(
        &self,
        agent_id: &str,
        at: DateTime<Utc>,
    ) -> Result<DateTime<Utc>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let effective = advance_agent_human_prompt_at_conn(&tx, agent_id, at)?;
        tx.commit()?;
        Ok(effective)
    }

    pub fn get_agent(&self, agent_id: &str) -> Result<Option<AgentSummary>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
        let mut agent = conn
            .query_row(&sql, params![agent_id], map_agent_row)
            .optional()?;
        if let Some(ref mut ag) = agent {
            ag.queued_prompts = load_queued_prompts_for_agent(&conn, &ag.agent_id)?;
        }
        Ok(agent)
    }

    /// Atomically inspect an agent's authoritative persisted summary and all applicable
    /// permission rules for its working directory while running `f` under the store's `conn`
    /// serialization mutex — the exact lock held by EVERY mode commit (including provider
    /// control-op settlement) and EVERY permission-rule mutation.
    pub fn with_agent_and_permission_rules_locked<T, E, F>(
        &self,
        agent_id: &str,
        f: F,
    ) -> Result<Result<T, E>, StoreError>
    where
        F: FnOnce(Option<AgentSummary>, Vec<orbit_protocol::PermissionRuleRecord>) -> Result<T, E>,
    {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
        let agent = conn
            .query_row(&sql, params![agent_id], map_agent_row)
            .optional()?;
        let rules = if let Some(ref ag) = agent {
            permission_rules::list_permission_rules_on_conn(&conn, Some(&ag.cwd))?
        } else {
            Vec::new()
        };
        Ok(f(agent, rules))
    }

    pub fn enqueue_agent_prompt(
        &self,
        agent_id: &str,
        queue_id: &str,
        wire_prompt: &str,
        display_prompt: &str,
        badges: &[PromptBadge],
    ) -> Result<QueuedPromptView, StoreError> {
        self.enqueue_agent_prompt_with_human_flag(
            agent_id,
            queue_id,
            wire_prompt,
            display_prompt,
            badges,
            true,
        )
    }

    pub fn enqueue_agent_prompt_with_human_flag(
        &self,
        agent_id: &str,
        queue_id: &str,
        wire_prompt: &str,
        display_prompt: &str,
        badges: &[PromptBadge],
        record_human_prompt: bool,
    ) -> Result<QueuedPromptView, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        // Never let a client-supplied `queue_id` collide with and overwrite another agent's row,
        // and treat retrying the same `(agent_id, queue_id)` as idempotent without re-advancing
        // `last_human_prompt_at`.
        let existing_row: Option<(String, String, String, String)> = tx
            .query_row(
                "SELECT agent_id, display_prompt, badges_json, created_at
                 FROM agent_queued_prompts
                 WHERE queue_id = ?1",
                params![queue_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        if let Some((owner, existing_display, existing_badges_json, existing_created_at)) =
            &existing_row
            && owner == agent_id
        {
            let existing_badges: Vec<PromptBadge> =
                serde_json::from_str(existing_badges_json).unwrap_or_default();
            tx.commit()?;
            return Ok(QueuedPromptView {
                queue_id: queue_id.to_string(),
                display_text: existing_display.clone(),
                badges: existing_badges,
                created_at: parse_ts(existing_created_at),
            });
        }
        // If this `queue_id` was already drained/dispatched and persisted as a `UserPrompt`
        // (with `message_id == queue_id` or PR-3's `u_q_<queue_id>`), treat late client retries
        // as an idempotent no-op so we neither re-enqueue a duplicate turn nor re-advance
        // `last_human_prompt_at`.
        let existing_dispatched =
            match find_user_prompt_by_message_id_conn(&tx, agent_id, queue_id)? {
                Some(found) => Some(found),
                None if !queue_id.starts_with("u_q_") => {
                    find_user_prompt_by_message_id_conn(&tx, agent_id, &format!("u_q_{queue_id}"))?
                }
                None => None,
            };
        if let Some((_turn_id, existing_text, existing_badges, existing_ts)) = existing_dispatched {
            tx.commit()?;
            return Ok(QueuedPromptView {
                queue_id: queue_id.to_string(),
                display_text: existing_text,
                badges: existing_badges,
                created_at: existing_ts,
            });
        }
        let next_order: i64 = tx.query_row(
            "SELECT COALESCE(MAX(sort_order), 0) + 1 FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
            |r| r.get(0),
        )?;
        let now = Utc::now();
        let effective_qid = match existing_row {
            Some((owner, _, _, _)) if owner != agent_id => {
                format!(
                    "{agent_id}_{queue_id}_{}",
                    now.timestamp_nanos_opt().unwrap_or(0)
                )
            }
            _ => queue_id.to_string(),
        };
        let badges_json = serde_json::to_string(badges)?;
        tx.execute(
            "INSERT INTO agent_queued_prompts
             (queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                effective_qid,
                agent_id,
                next_order,
                wire_prompt,
                display_prompt,
                badges_json,
                now.to_rfc3339(),
            ],
        )?;
        if record_human_prompt {
            advance_agent_human_prompt_at_conn(&tx, agent_id, now)?;
        }
        tx.commit()?;
        Ok(QueuedPromptView {
            queue_id: effective_qid,
            display_text: display_prompt.to_string(),
            badges: badges.to_vec(),
            created_at: now,
        })
    }

    /// Re-insert a previously taken queued prompt at the front of `agent_id`'s FIFO queue
    /// (preserving its `queue_id`, `created_at`, and ordering ahead of later queued items).
    pub fn requeue_agent_prompt_front(
        &self,
        agent_id: &str,
        item: &StoredQueuedPrompt,
    ) -> Result<QueuedPromptView, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        let min_order: Option<i64> = tx.query_row(
            "SELECT MIN(sort_order) FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
            |r| r.get(0),
        )?;
        let front_order = min_order.map_or(1, |m| m.saturating_sub(1));
        let badges_json = serde_json::to_string(&item.badges)?;
        tx.execute(
            "INSERT OR REPLACE INTO agent_queued_prompts
             (queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                item.queue_id,
                agent_id,
                front_order,
                item.wire_prompt,
                item.display_prompt,
                badges_json,
                item.created_at.to_rfc3339(),
            ],
        )?;
        tx.commit()?;
        Ok(QueuedPromptView {
            queue_id: item.queue_id.clone(),
            display_text: item.display_prompt.clone(),
            badges: item.badges.clone(),
            created_at: item.created_at,
        })
    }

    /// Restore a previously taken queued prompt at its exact original `sort_order` and
    /// `created_at`, preserving both FIFO position and idempotent `queue_id`.
    pub fn restore_queued_prompt(
        &self,
        agent_id: &str,
        item: &StoredQueuedPrompt,
    ) -> Result<QueuedPromptView, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        let existing_owner: Option<String> = tx
            .query_row(
                "SELECT agent_id FROM agent_queued_prompts WHERE queue_id = ?1",
                params![item.queue_id],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(owner) = existing_owner
            && owner != agent_id
        {
            return Err(StoreError::InvalidArgument(format!(
                "queue_id `{}` belongs to another agent",
                item.queue_id
            )));
        }
        // If a concurrent reorder already reassigned another item onto `item.sort_order`,
        // shift existing items at or after `item.sort_order` up by 1 so `sort_order` values
        // remain strictly unique and `item` restores cleanly at its original slot without
        // colliding or drifting to the tail (R3-04).
        let collision: bool = tx.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM agent_queued_prompts
                WHERE agent_id = ?1 AND sort_order = ?2 AND queue_id != ?3
            )",
            params![agent_id, item.sort_order, item.queue_id],
            |r| r.get::<_, i64>(0),
        )? != 0;
        if collision {
            tx.execute(
                "UPDATE agent_queued_prompts
                 SET sort_order = sort_order + 1
                 WHERE agent_id = ?1 AND sort_order >= ?2 AND queue_id != ?3",
                params![agent_id, item.sort_order, item.queue_id],
            )?;
        }
        let badges_json = serde_json::to_string(&item.badges)?;
        tx.execute(
            "INSERT OR REPLACE INTO agent_queued_prompts
             (queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                item.queue_id,
                agent_id,
                item.sort_order,
                item.wire_prompt,
                item.display_prompt,
                badges_json,
                item.created_at.to_rfc3339(),
            ],
        )?;
        tx.commit()?;
        Ok(QueuedPromptView {
            queue_id: item.queue_id.clone(),
            display_text: item.display_prompt.clone(),
            badges: item.badges.clone(),
            created_at: item.created_at,
        })
    }

    pub fn remove_queued_prompt(&self, agent_id: &str, queue_id: &str) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let affected = conn.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
            params![agent_id, queue_id],
        )?;
        Ok(affected > 0)
    }

    pub fn peek_queued_prompt(
        &self,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<Option<StoredQueuedPrompt>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let item = conn
            .query_row(
                "SELECT queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at
                 FROM agent_queued_prompts
                 WHERE agent_id = ?1 AND queue_id = ?2",
                params![agent_id, queue_id],
                map_stored_queued_prompt_row,
            )
            .optional()?;
        Ok(item)
    }

    pub fn take_queued_prompt(
        &self,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<Option<StoredQueuedPrompt>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        let item = tx
            .query_row(
                "SELECT queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at
                 FROM agent_queued_prompts
                 WHERE agent_id = ?1 AND queue_id = ?2",
                params![agent_id, queue_id],
                map_stored_queued_prompt_row,
            )
            .optional()?;
        if item.is_some() {
            tx.execute(
                "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
                params![agent_id, queue_id],
            )?;
        }
        tx.commit()?;
        Ok(item)
    }

    /// Read-only peek of the next FIFO queued prompt for `agent_id` without deleting it.
    /// Used by cancellable async ingestion paths so aborting mid-await never loses a queued prompt.
    pub fn peek_next_queued_prompt(
        &self,
        agent_id: &str,
    ) -> Result<Option<StoredQueuedPrompt>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.query_row(
            "SELECT queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at
             FROM agent_queued_prompts
             WHERE agent_id = ?1
             ORDER BY sort_order ASC, rowid ASC
             LIMIT 1",
            params![agent_id],
            map_stored_queued_prompt_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn pop_next_queued_prompt(
        &self,
        agent_id: &str,
    ) -> Result<Option<StoredQueuedPrompt>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        let item = tx
            .query_row(
                "SELECT queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at
                 FROM agent_queued_prompts
                 WHERE agent_id = ?1
                 ORDER BY sort_order ASC, rowid ASC
                 LIMIT 1",
                params![agent_id],
                map_stored_queued_prompt_row,
            )
            .optional()?;
        if let Some(ref found) = item {
            tx.execute(
                "DELETE FROM agent_queued_prompts WHERE queue_id = ?1",
                params![found.queue_id],
            )?;
        }
        tx.commit()?;
        Ok(item)
    }

    pub fn clear_queued_prompts(&self, agent_id: &str) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let affected = conn.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;
        Ok(affected)
    }

    pub fn reorder_queued_prompts(
        &self,
        agent_id: &str,
        queue_ids: &[String],
    ) -> Result<bool, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        let current_ids: Vec<String> = {
            let mut stmt = tx.prepare(
                "SELECT queue_id FROM agent_queued_prompts
                 WHERE agent_id = ?1
                 ORDER BY sort_order ASC, rowid ASC",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;
            rows.collect::<Result<Vec<_>, _>>()?
        };
        if current_ids.len() < 2 {
            return Ok(false);
        }

        let current_set: std::collections::HashSet<&str> =
            current_ids.iter().map(String::as_str).collect();
        let mut next_order: Vec<String> = Vec::with_capacity(current_ids.len());
        let mut seen: std::collections::HashSet<&str> =
            std::collections::HashSet::with_capacity(current_ids.len());
        for qid in queue_ids {
            if current_set.contains(qid.as_str()) && seen.insert(qid.as_str()) {
                next_order.push(qid.clone());
            }
        }
        // Preserve any concurrently enqueued items not yet known to the caller at the tail.
        for qid in &current_ids {
            if seen.insert(qid.as_str()) {
                next_order.push(qid.clone());
            }
        }

        if next_order == current_ids {
            return Ok(false);
        }

        for (idx, qid) in next_order.iter().enumerate() {
            tx.execute(
                "UPDATE agent_queued_prompts SET sort_order = ?1 WHERE agent_id = ?2 AND queue_id = ?3",
                params![(idx as i64) + 1, agent_id, qid],
            )?;
        }
        tx.commit()?;
        Ok(true)
    }

    /// Allocates a strictly globally monotonic cross-instance field write version inside an active
    /// SQLite transaction without changing `PRAGMA user_version` (`R40-04`).
    pub(crate) fn allocate_next_field_version_tx(
        tx: &rusqlite::Transaction<'_>,
    ) -> Result<i64, StoreError> {
        let cur: i64 = tx
            .query_row(
                "SELECT COALESCE(CAST(value_json AS INTEGER), 0)
                 FROM host_kv
                 WHERE key = 'agent_field_version_seq'",
                [],
                |r| r.get(0),
            )
            .optional()?
            .unwrap_or(0);
        let max_ops: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(op_seq), 0) FROM shim_control_operations",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let max_vers: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(version), 0) FROM agent_field_versions",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let next = cur.max(max_ops).max(max_vers).saturating_add(1);
        let now_ms = Utc::now().timestamp_millis();
        tx.execute(
            "INSERT INTO host_kv (key, value_json, updated_at_ms)
             VALUES ('agent_field_version_seq', ?1, ?2)
             ON CONFLICT(key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = excluded.updated_at_ms",
            params![next.to_string(), now_ms],
        )?;
        Ok(next)
    }

    fn rfc3339_exact_eq(candidate: &str, baseline: &str) -> bool {
        let c = candidate.trim();
        let b = baseline.trim();
        if c.is_empty() || b.is_empty() {
            return false;
        }
        if c == b {
            return true;
        }
        match (
            chrono::DateTime::parse_from_rfc3339(c),
            chrono::DateTime::parse_from_rfc3339(b),
        ) {
            (Ok(ct), Ok(bt)) => ct == bt,
            _ => false,
        }
    }

    /// Allocates a strictly monotonic RFC3339 transaction timestamp for `(agent_id, fields)`
    /// (`R44-01`): guarantees every distinct SQLite write transaction touching any field in
    /// `fields` receives a timestamp strictly greater (`>= +1ns`) than any prior
    /// `agent_field_versions.updated_at` or applied `shim_control_operations.updated_at` for those
    /// fields, while a single control settlement transaction writes the exact same timestamp into
    /// both `shim_control_operations.updated_at` and `agent_field_versions.updated_at`.
    pub(crate) fn next_monotonic_field_timestamp_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        fields: &[&str],
    ) -> Result<String, StoreError> {
        let mut candidate = Utc::now();
        for &field in fields {
            if field.is_empty() {
                continue;
            }
            let prev_ver_ts: Option<String> = tx
                .query_row(
                    "SELECT updated_at FROM agent_field_versions
                     WHERE agent_id = ?1 AND field = ?2",
                    params![agent_id, field],
                    |r| r.get(0),
                )
                .optional()?;
            if let Some(ref ts) = prev_ver_ts
                && let Ok(parsed) = chrono::DateTime::parse_from_rfc3339(ts.trim())
            {
                let prev_utc = parsed.with_timezone(&Utc);
                if candidate <= prev_utc {
                    candidate = prev_utc + chrono::Duration::nanoseconds(1);
                }
            }
            let mut stmt = tx.prepare(
                "SELECT updated_at FROM shim_control_operations
                 WHERE agent_id = ?1 AND target_field = ?2 AND status = 'applied'",
            )?;
            let mut rows = stmt.query(params![agent_id, field])?;
            while let Some(row) = rows.next()? {
                let ts: String = row.get(0)?;
                if let Ok(parsed) = chrono::DateTime::parse_from_rfc3339(ts.trim()) {
                    let prev_utc = parsed.with_timezone(&Utc);
                    if candidate <= prev_utc {
                        candidate = prev_utc + chrono::Duration::nanoseconds(1);
                    }
                }
            }
        }
        Ok(candidate.to_rfc3339())
    }

    fn agent_current_field_matches_target_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        field: &str,
        target_value: &str,
    ) -> Result<bool, StoreError> {
        let row: Option<(String, Option<String>, Option<String>, i64)> = tx
            .query_row(
                "SELECT mode_json, model, effort_json, fast_mode FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let Some((mode_json, model, effort_json, fast_mode)) = row else {
            return Ok(false);
        };
        let matches = match field {
            "mode" => mode_json == target_value,
            "model" => model.as_deref().unwrap_or("") == target_value,
            "effort" => effort_json.as_deref().unwrap_or("") == target_value,
            "fast_mode" => {
                let expected = target_value == "true" || target_value == "1";
                (fast_mode != 0) == expected
            }
            _ => false,
        };
        Ok(matches)
    }

    /// Monotonically advances the current projected write version for `(agent_id, field)` so an
    /// older physical shim instance's delayed confirmation can NEVER regress a newer instance's
    /// adopted setting (`R40-04` / `R42-02`). Records `source_op_id` (`""` for local writes).
    pub(crate) fn advance_agent_field_version_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        field: &str,
        version: i64,
        now_str: &str,
        source_op_id: &str,
    ) -> Result<(), StoreError> {
        if field.is_empty() || version <= 0 {
            return Ok(());
        }
        tx.execute(
            "INSERT INTO agent_field_versions (agent_id, field, version, updated_at, source_op_id)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(agent_id, field) DO UPDATE SET
                version = CASE
                    WHEN excluded.version > agent_field_versions.version THEN excluded.version
                    ELSE agent_field_versions.version
                END,
                updated_at = CASE
                    WHEN excluded.version > agent_field_versions.version THEN excluded.updated_at
                    ELSE agent_field_versions.updated_at
                END,
                source_op_id = CASE
                    WHEN excluded.version > agent_field_versions.version THEN excluded.source_op_id
                    ELSE agent_field_versions.source_op_id
                END",
            params![agent_id, field, version, now_str, source_op_id],
        )?;
        Ok(())
    }

    pub fn update_agent_mode(&self, agent_id: &str, mode: &SessionMode) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mode_json = serde_json::to_string(mode)?;
        let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, &["mode"])?;
        tx.execute(
            "UPDATE agents SET mode_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
            params![mode_json, now, agent_id],
        )?;
        let ver = Self::allocate_next_field_version_tx(&tx)?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "mode", ver, &now, "")?;
        tx.commit()?;
        Ok(())
    }

    pub fn update_agent_config(
        &self,
        agent_id: &str,
        model: Option<&str>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let effort_json = effort.as_ref().map(serde_json::to_string).transpose()?;
        let fields: &[&str] = if fast_mode.is_some() {
            &["model", "effort", "fast_mode"]
        } else {
            &["model", "effort"]
        };
        let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, fields)?;
        if let Some(fm) = fast_mode {
            tx.execute(
                "UPDATE agents SET model = ?1, effort_json = ?2, fast_mode = ?3, updated_at = ?4 WHERE agent_id = ?5",
                params![model, effort_json, i64::from(fm), now, agent_id],
            )?;
        } else {
            tx.execute(
                "UPDATE agents SET model = ?1, effort_json = ?2, updated_at = ?3 WHERE agent_id = ?4",
                params![model, effort_json, now, agent_id],
            )?;
        }
        let ver = Self::allocate_next_field_version_tx(&tx)?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "model", ver, &now, "")?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "effort", ver, &now, "")?;
        if fast_mode.is_some() {
            Self::advance_agent_field_version_tx(&tx, agent_id, "fast_mode", ver, &now, "")?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn update_agent_model(
        &self,
        agent_id: &str,
        model: Option<&str>,
        fast_mode: Option<bool>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let fields: &[&str] = if fast_mode.is_some() {
            &["model", "fast_mode"]
        } else {
            &["model"]
        };
        let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, fields)?;
        if let Some(fm) = fast_mode {
            tx.execute(
                "UPDATE agents SET model = ?1, fast_mode = ?2, updated_at = ?3 WHERE agent_id = ?4",
                params![model, i64::from(fm), now, agent_id],
            )?;
        } else {
            tx.execute(
                "UPDATE agents SET model = ?1, updated_at = ?2 WHERE agent_id = ?3",
                params![model, now, agent_id],
            )?;
        }
        let ver = Self::allocate_next_field_version_tx(&tx)?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "model", ver, &now, "")?;
        if fast_mode.is_some() {
            Self::advance_agent_field_version_tx(&tx, agent_id, "fast_mode", ver, &now, "")?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn switch_agent_provider(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        model: Option<&str>,
        effort: Option<ReasoningEffort>,
        fast_mode: bool,
        acp_agent_id: Option<&str>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let provider_json = serde_json::to_string(&provider)?;
        let effort_json = effort.as_ref().map(serde_json::to_string).transpose()?;
        let status_json = serde_json::to_string(&AgentStatus::Idle)?;
        let now = Self::next_monotonic_field_timestamp_tx(
            &tx,
            agent_id,
            &["model", "effort", "fast_mode"],
        )?;
        let clean_acp_id = if provider == ProviderKind::Acp {
            acp_agent_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
        } else {
            None
        };
        tx.execute(
            "UPDATE agents
             SET provider_json = ?1, model = ?2, effort_json = ?3, fast_mode = ?4,
                 persistence_ref = NULL, status_json = ?5, updated_at = ?6, acp_agent_id = ?7
             WHERE agent_id = ?8",
            params![
                provider_json,
                model,
                effort_json,
                i64::from(fast_mode),
                status_json,
                now,
                clean_acp_id,
                agent_id
            ],
        )?;
        let ver = Self::allocate_next_field_version_tx(&tx)?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "model", ver, &now, "")?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "effort", ver, &now, "")?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "fast_mode", ver, &now, "")?;
        tx.commit()?;
        Ok(())
    }

    pub fn latest_user_prompt_seq(&self, agent_id: &str) -> Result<u64, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        Ok(conn.query_row("SELECT COALESCE(MAX(seq),0) FROM timeline_events WHERE agent_id=? AND event_type='user_prompt'",[agent_id],|r|r.get(0))?)
    }

    pub fn clear_context_for_handoff(&self, agent_id: &str) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        tx.execute(
            "UPDATE agents SET persistence_ref=NULL WHERE agent_id=?",
            [agent_id],
        )?;
        tx.execute(
            "DELETE FROM agent_context_telemetry WHERE agent_id=?",
            [agent_id],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn set_persistence_ref(&self, agent_id: &str, pref: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE agents SET persistence_ref = ?1, updated_at = ?2 WHERE agent_id = ?3",
            params![pref, Utc::now().to_rfc3339(), agent_id],
        )?;
        Ok(())
    }

    /// Update an existing agent's active account slot and monotonic generation in `labels_json`,
    /// optionally clearing `persistence_ref` when switching falls back to Tier-2 structured handoff.
    pub fn update_agent_account_slot(
        &self,
        agent_id: &str,
        slot_id: &str,
        generation: u64,
        clear_persistence_ref: bool,
    ) -> Result<Option<AgentSummary>, StoreError> {
        {
            let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            let tx = conn.transaction()?;
            let existing_labels: Option<String> = tx
                .query_row(
                    "SELECT labels_json FROM agents WHERE agent_id = ?1",
                    params![agent_id],
                    |r| r.get(0),
                )
                .optional()?;
            let Some(raw_labels) = existing_labels else {
                return Ok(None);
            };
            let mut labels: HashMap<String, String> =
                serde_json::from_str(&raw_labels).unwrap_or_default();
            labels.insert(
                orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
                slot_id.to_string(),
            );
            labels.insert(
                orbit_protocol::LABEL_ACCOUNT_GENERATION.to_string(),
                generation.to_string(),
            );
            let next_labels_json = serde_json::to_string(&labels)?;
            let now = Utc::now().to_rfc3339();
            if clear_persistence_ref {
                tx.execute(
                    "UPDATE agents
                     SET labels_json = ?1, persistence_ref = NULL, updated_at = ?2
                     WHERE agent_id = ?3",
                    params![next_labels_json, now, agent_id],
                )?;
            } else {
                tx.execute(
                    "UPDATE agents
                     SET labels_json = ?1, updated_at = ?2
                     WHERE agent_id = ?3",
                    params![next_labels_json, now, agent_id],
                )?;
            }
            tx.commit()?;
        }
        self.get_agent(agent_id)
    }

    pub fn get_agent_shim_cursor(&self, agent_id: &str) -> Option<u64> {
        let key = format!("shim_cursor:{agent_id}");
        let conn = self.conn.lock().ok()?;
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
        let Ok(conn) = self.conn.lock() else {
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
        let tx = conn.transaction()?;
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
        let Ok(conn) = self.conn.lock() else {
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
    fn filter_out_authoritative_digest(rejected_csv: &str, authoritative_exp: &str) -> String {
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
        let tx = conn.transaction()?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let tx = conn.transaction()?;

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

    /// Updates `agents.status_json` and `updated_at` WITHOUT inserting a `timeline_events` row
    /// (`R30-03`), allowing a conflict-fenced turn to settle the live agent back to `Idle` so
    /// unrelated subsequent turns can run normally while keeping zero post-conflict rows in
    /// `timeline_events`.
    pub fn update_agent_status_without_timeline(
        &self,
        agent_id: &str,
        status: &AgentStatus,
    ) -> Result<Option<AgentSummary>, StoreError> {
        let now_str = Utc::now().to_rfc3339();
        let status_json = serde_json::to_string(status)?;
        {
            let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            conn.execute(
                "UPDATE agents SET status_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
                params![status_json, now_str, agent_id],
            )?;
        }
        self.get_agent(agent_id)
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
        let tx = conn.transaction()?;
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

    fn set_agent_shim_cursor_for_generation_in_tx(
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

    fn compute_next_rpc_id_in_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
    ) -> Result<i64, StoreError> {
        let existing_wm: Option<i64> = tx
            .query_row(
                "SELECT next_rpc_id FROM shim_rpc_id_watermarks
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3",
                params![agent_id, shim_generation_id, shim_instance_id],
                |r| r.get(0),
            )
            .optional()?;
        let max_binding: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(rpc_id_num), 0) FROM shim_rpc_bindings
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3",
                params![agent_id, shim_generation_id, shim_instance_id],
                |r| r.get(0),
            )
            .unwrap_or(0);
        Ok(min_id
            .max(1)
            .max(existing_wm.unwrap_or(1))
            .max(max_binding.saturating_add(1)))
    }

    /// Reads the durable monotonic next JSON-RPC request ID watermark scoped strictly to
    /// `(agent_id, shim_generation_id, shim_instance_id)` (`R35-01`). Returns `None` on pre-R35
    /// databases that have not yet persisted a watermark for this physical shim instance.
    pub fn get_shim_rpc_id_watermark(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Option<i64> {
        let conn = self.conn.lock().ok()?;
        conn.query_row(
            "SELECT next_rpc_id FROM shim_rpc_id_watermarks
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3",
            params![agent_id, shim_generation_id, shim_instance_id],
            |r| r.get::<_, i64>(0),
        )
        .optional()
        .ok()
        .flatten()
    }

    /// Atomically reserves the next strictly monotonic JSON-RPC request ID (`>= min_id`,
    /// `>= persisted_watermark`, `> max(shim_rpc_bindings.rpc_id_num)`) and advances
    /// `shim_rpc_id_watermarks.next_rpc_id` BEFORE writing a non-bound handshake request to shim
    /// stdin (`R35-01`). Never decremented when settled `shim_rpc_bindings` are pruned.
    pub fn reserve_shim_rpc_id(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
    ) -> Result<i64, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let allocated = Self::compute_next_rpc_id_in_tx(
            &tx,
            agent_id,
            shim_generation_id,
            shim_instance_id,
            min_id,
        )?;
        let next_wm = allocated.saturating_add(1);
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO shim_rpc_id_watermarks (
                agent_id, shim_generation_id, shim_instance_id, next_rpc_id, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(agent_id, shim_generation_id, shim_instance_id) DO UPDATE SET
                next_rpc_id = MAX(shim_rpc_id_watermarks.next_rpc_id, excluded.next_rpc_id),
                updated_at = excluded.updated_at",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                next_wm,
                now_str,
            ],
        )?;
        tx.commit()?;
        Ok(allocated)
    }

    /// Atomically reserves the next strictly monotonic JSON-RPC request ID, inserts its durable
    /// `shim_rpc_bindings` row (`kind = "prompt"` or `"control"`), and advances
    /// `shim_rpc_id_watermarks` inside ONE SQLite transaction BEFORE writing to shim stdin
    /// (`R35-01` / `R35-02`). If the binding insert is rejected (e.g., DB error or SQLite trigger),
    /// the entire transaction rolls back and returns `Err`.
    #[allow(clippy::too_many_arguments)]
    pub fn reserve_and_persist_shim_rpc_binding(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        kind: &str,
        turn_id: &str,
        method: &str,
    ) -> Result<i64, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let allocated = Self::compute_next_rpc_id_in_tx(
            &tx,
            agent_id,
            shim_generation_id,
            shim_instance_id,
            min_id,
        )?;
        let rpc_key = format!("n:{allocated}");
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO shim_rpc_bindings (
                agent_id, shim_generation_id, shim_instance_id, rpc_key, rpc_id_num,
                kind, turn_id, method, resolved_at_shim_seq, created_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 0, ?9)
             ON CONFLICT(agent_id, shim_generation_id, shim_instance_id, rpc_key) DO UPDATE SET
                rpc_id_num = excluded.rpc_id_num,
                kind = excluded.kind,
                turn_id = CASE WHEN excluded.turn_id != '' THEN excluded.turn_id ELSE shim_rpc_bindings.turn_id END,
                method = CASE WHEN excluded.method != '' THEN excluded.method ELSE shim_rpc_bindings.method END",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                rpc_key,
                allocated,
                kind,
                turn_id,
                method,
                now_str,
            ],
        )?;
        let next_wm = allocated.saturating_add(1);
        tx.execute(
            "INSERT INTO shim_rpc_id_watermarks (
                agent_id, shim_generation_id, shim_instance_id, next_rpc_id, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(agent_id, shim_generation_id, shim_instance_id) DO UPDATE SET
                next_rpc_id = MAX(shim_rpc_id_watermarks.next_rpc_id, excluded.next_rpc_id),
                updated_at = excluded.updated_at",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                next_wm,
                now_str,
            ],
        )?;
        tx.commit()?;
        Ok(allocated)
    }

    /// Atomically reserves contiguous strictly monotonic JSON-RPC request IDs, inserts ALL
    /// requested `shim_rpc_bindings` rows (`(kind, turn_id, method)`), and advances
    /// `shim_rpc_id_watermarks` inside ONE SQLite transaction BEFORE writing ANY bytes to shim
    /// stdin (`R36-02`). If ANY item in the batch is rejected (e.g., DB error or SQLite trigger on
    /// the 1st or N-th sub-operation), the entire transaction rolls back: 0 rows are inserted,
    /// `shim_rpc_id_watermarks` stays unchanged, and the exact underlying `StoreError` is returned.
    pub fn reserve_and_persist_shim_rpc_bindings_batch(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        items: &[(&str, &str, &str)],
    ) -> Result<Vec<i64>, StoreError> {
        let wrapped: Vec<(&str, &str, &str, &str, &str)> =
            items.iter().map(|(k, t, m)| (*k, *t, *m, "", "")).collect();
        self.reserve_and_persist_control_op_batch(
            agent_id,
            shim_generation_id,
            shim_instance_id,
            min_id,
            None,
            &wrapped,
        )
    }

    /// Atomically reserves contiguous strictly monotonic JSON-RPC / control request IDs, inserts
    /// ALL `shim_rpc_bindings` rows, optionally records ALL `shim_control_operations` rows under
    /// `op_id` (`status = 'reserved'` with stamped `request_payload` for crash-safe resumption),
    /// and advances `shim_rpc_id_watermarks` inside ONE `IMMEDIATE` SQLite transaction BEFORE
    /// writing ANY bytes to shim stdin (`R36-02` / `R37-01` / `R37-02` / `R38-01` / `R38-03`).
    pub fn reserve_and_persist_control_op_batch(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        op_id: Option<&str>,
        items: &[(&str, &str, &str, &str, &str)],
    ) -> Result<Vec<i64>, StoreError> {
        let wrapped: Vec<ControlOpBatchItem<'_>> = items
            .iter()
            .map(
                |(kind, turn_id, method, target_field, target_value)| ControlOpBatchItem {
                    kind,
                    turn_id,
                    method,
                    target_field,
                    target_value,
                    wire_template_json: "",
                },
            )
            .collect();
        self.reserve_and_persist_control_op_batch_with_payloads(
            agent_id,
            shim_generation_id,
            shim_instance_id,
            min_id,
            op_id,
            &wrapped,
        )
        .map(|rows| rows.into_iter().map(|(id, _, _)| id).collect())
    }

    /// Full batch reservation with canonical stamped `request_payload` persistence (`R38-01` /
    /// `R38-03`). Returns `(allocated_id, rpc_key, stamped_request_payload)` for each item.
    /// Every row persisted into `shim_control_operations` starts in `status = 'reserved'`.
    pub fn reserve_and_persist_control_op_batch_with_payloads(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        op_id: Option<&str>,
        items: &[ControlOpBatchItem<'_>],
    ) -> Result<Vec<(i64, String, String)>, StoreError> {
        if items.is_empty() {
            return Ok(Vec::new());
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let start_id = Self::compute_next_rpc_id_in_tx(
            &tx,
            agent_id,
            shim_generation_id,
            shim_instance_id,
            min_id,
        )?;
        let now_str = Utc::now().to_rfc3339();
        let clean_op_id = op_id.map(str::trim).filter(|s| !s.is_empty());
        let mut out = Vec::with_capacity(items.len());
        for (idx, item) in items.iter().enumerate() {
            let allocated = start_id.saturating_add(idx as i64);
            let (binding_kind, rpc_key, stamped_payload) = match item.kind {
                "control_claude" => {
                    let key = format!("ctrl_{allocated}");
                    let payload = if item.wire_template_json.is_empty() {
                        String::new()
                    } else {
                        let mut val: serde_json::Value =
                            serde_json::from_str(item.wire_template_json)?;
                        if let Some(obj) = val.as_object_mut() {
                            obj.insert(
                                "request_id".to_string(),
                                serde_json::Value::String(key.clone()),
                            );
                        }
                        serde_json::to_string(&val)?
                    };
                    ("control", key, payload)
                }
                "control_pi" => {
                    let key = format!("n:{allocated}");
                    let cmd_id = format!("pi_cmd_{allocated}");
                    let payload = if item.wire_template_json.is_empty() {
                        String::new()
                    } else {
                        let mut val: serde_json::Value =
                            serde_json::from_str(item.wire_template_json)?;
                        if let Some(obj) = val.as_object_mut() {
                            obj.insert("id".to_string(), serde_json::Value::String(cmd_id));
                        }
                        serde_json::to_string(&val)?
                    };
                    ("control", key, payload)
                }
                other => {
                    let key = format!("n:{allocated}");
                    let payload = if item.wire_template_json.is_empty() {
                        String::new()
                    } else {
                        let mut val: serde_json::Value =
                            serde_json::from_str(item.wire_template_json)?;
                        if let Some(obj) = val.as_object_mut() {
                            obj.insert("id".to_string(), serde_json::json!(allocated));
                        }
                        serde_json::to_string(&val)?
                    };
                    (other, key, payload)
                }
            };
            tx.execute(
                "INSERT INTO shim_rpc_bindings (
                    agent_id, shim_generation_id, shim_instance_id, rpc_key, rpc_id_num,
                    kind, turn_id, method, resolved_at_shim_seq, created_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 0, ?9)
                 ON CONFLICT(agent_id, shim_generation_id, shim_instance_id, rpc_key) DO UPDATE SET
                    rpc_id_num = excluded.rpc_id_num,
                    kind = excluded.kind,
                    turn_id = CASE WHEN excluded.turn_id != '' THEN excluded.turn_id ELSE shim_rpc_bindings.turn_id END,
                    method = CASE WHEN excluded.method != '' THEN excluded.method ELSE shim_rpc_bindings.method END",
                params![
                    agent_id,
                    shim_generation_id,
                    shim_instance_id,
                    rpc_key,
                    allocated,
                    binding_kind,
                    item.turn_id,
                    item.method,
                    now_str,
                ],
            )?;
            if let Some(oid) = clean_op_id {
                let op_seq = Self::allocate_next_field_version_tx(&tx)?;
                tx.execute(
                    "INSERT INTO shim_control_operations (
                        op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                        rpc_key, rpc_id_num, op_seq, method, target_field, target_value,
                        request_payload, status, error_message, resolved_at_shim_seq,
                        created_at, updated_at
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, 'reserved', '', 0, ?13, ?13)
                     ON CONFLICT(op_id, sub_index) DO UPDATE SET
                        rpc_key = excluded.rpc_key,
                        rpc_id_num = excluded.rpc_id_num,
                        op_seq = MAX(shim_control_operations.op_seq, excluded.op_seq),
                        method = excluded.method,
                        target_field = excluded.target_field,
                        target_value = excluded.target_value,
                        request_payload = excluded.request_payload,
                        status = 'reserved',
                        error_message = '',
                        updated_at = excluded.updated_at",
                    params![
                        oid,
                        idx as i64,
                        agent_id,
                        shim_generation_id,
                        shim_instance_id,
                        rpc_key,
                        allocated,
                        op_seq,
                        item.method,
                        item.target_field,
                        item.target_value,
                        stamped_payload,
                        now_str,
                    ],
                )?;
            }
            out.push((allocated, rpc_key, stamped_payload));
        }
        let next_wm = start_id.saturating_add(items.len() as i64);
        tx.execute(
            "INSERT INTO shim_rpc_id_watermarks (
                agent_id, shim_generation_id, shim_instance_id, next_rpc_id, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(agent_id, shim_generation_id, shim_instance_id) DO UPDATE SET
                next_rpc_id = MAX(shim_rpc_id_watermarks.next_rpc_id, excluded.next_rpc_id),
                updated_at = excluded.updated_at",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                next_wm,
                now_str,
            ],
        )?;
        tx.commit()?;
        Ok(out)
    }

    /// Atomically claims `(op_id, sub_index)` for physical dispatch to `shim.stdin` inside ONE
    /// `IMMEDIATE` transaction (`R38-03` / `R39-01` / `R39-02`):
    /// - Checks whether any strictly newer control sub-item (`rpc_id_num > item.rpc_id_num`) for
    ///   the SAME `(agent_id, shim_generation_id, shim_instance_id, target_field)` is already
    ///   `'dispatched'` or `'applied'`.
    /// - If superseded: atomically marks `(op_id, sub_index)` `'cancelled'` with
    ///   `"superseded by newer control operation <newer_op_id>"`, deletes its unsent
    ///   `shim_rpc_bindings` row, and returns the next still-`'reserved'` sub-item of `op_id`
    ///   (if any) so later non-superseded fields in the same batch keep advancing.
    /// - Otherwise: transitions `'reserved' -> 'dispatched'` (or re-confirms `'dispatched'` when
    ///   `allow_dispatched_resend == true` after physical shim evidence proved 0 writes).
    pub fn claim_shim_control_op_item_for_dispatch(
        &self,
        op_id: &str,
        sub_index: i64,
        allow_dispatched_resend: bool,
    ) -> Result<ControlOpDispatchClaim, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let row: Option<StoredShimControlOperationItem> = tx
            .query_row(
                "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                        rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                        status, error_message, resolved_at_shim_seq
                 FROM shim_control_operations
                 WHERE op_id = ?1 AND sub_index = ?2
                 LIMIT 1",
                params![op_id, sub_index],
                Self::read_control_op_row,
            )
            .optional()?;
        let Some(item) = row else {
            return Ok(ControlOpDispatchClaim::NotClaimable);
        };
        let claimable =
            item.status == "reserved" || (allow_dispatched_resend && item.status == "dispatched");
        if !claimable {
            return Ok(ControlOpDispatchClaim::NotClaimable);
        }
        let now_str = Utc::now().to_rfc3339();
        if !item.target_field.is_empty() {
            let newer_op: Option<String> = tx
                .query_row(
                    "SELECT op_id FROM shim_control_operations
                     WHERE agent_id = ?1
                       AND shim_generation_id = ?2
                       AND shim_instance_id = ?3
                       AND target_field = ?4
                       AND rpc_id_num > ?5
                       AND status IN ('dispatched', 'applied')
                     ORDER BY rpc_id_num DESC
                     LIMIT 1",
                    params![
                        item.agent_id,
                        item.shim_generation_id,
                        item.shim_instance_id,
                        item.target_field,
                        item.rpc_id_num,
                    ],
                    |r| r.get(0),
                )
                .optional()?;
            if let Some(newer_op_id) = newer_op {
                let reason = format!("{CONTROL_OP_SUPERSEDED_PREFIX}{newer_op_id}");
                tx.execute(
                    "UPDATE shim_control_operations
                     SET status = 'cancelled', error_message = ?3, updated_at = ?4
                     WHERE op_id = ?1 AND sub_index = ?2",
                    params![op_id, sub_index, reason, now_str],
                )?;
                tx.execute(
                    "DELETE FROM shim_rpc_bindings
                     WHERE agent_id = ?1
                       AND shim_generation_id = ?2
                       AND shim_instance_id = ?3
                       AND rpc_key = ?4",
                    params![
                        item.agent_id,
                        item.shim_generation_id,
                        item.shim_instance_id,
                        item.rpc_key,
                    ],
                )?;
                let next_reserved_item = tx
                    .query_row(
                        "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                                rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                                status, error_message, resolved_at_shim_seq
                         FROM shim_control_operations
                         WHERE op_id = ?1
                           AND sub_index > ?2
                           AND status = 'reserved'
                         ORDER BY sub_index ASC
                         LIMIT 1",
                        params![op_id, sub_index],
                        Self::read_control_op_row,
                    )
                    .optional()?;
                tx.commit()?;
                return Ok(ControlOpDispatchClaim::Superseded {
                    newer_op_id,
                    reason,
                    next_reserved_item: next_reserved_item.map(Box::new),
                });
            }
        }
        if item.status == "reserved" {
            let changed = tx.execute(
                "UPDATE shim_control_operations
                 SET status = 'dispatched', updated_at = ?3
                 WHERE op_id = ?1 AND sub_index = ?2 AND status = 'reserved'",
                params![op_id, sub_index, now_str],
            )?;
            tx.commit()?;
            return Ok(if changed > 0 {
                ControlOpDispatchClaim::Claimed
            } else {
                ControlOpDispatchClaim::NotClaimable
            });
        }
        tx.execute(
            "UPDATE shim_control_operations
             SET updated_at = ?3
             WHERE op_id = ?1 AND sub_index = ?2 AND status = 'dispatched'",
            params![op_id, sub_index, now_str],
        )?;
        tx.commit()?;
        Ok(ControlOpDispatchClaim::Claimed)
    }

    /// Atomically transitions a single persisted control sub-item from `'reserved'` to
    /// `'dispatched'` right before writing its `request_payload` to `shim.stdin` (`R38-03`).
    /// Returns `Ok(true)` iff this call claimed the transition (deduplicated at-most-once guard).
    pub fn mark_shim_control_op_item_dispatched(
        &self,
        op_id: &str,
        sub_index: i64,
    ) -> Result<bool, StoreError> {
        Ok(matches!(
            self.claim_shim_control_op_item_for_dispatch(op_id, sub_index, false)?,
            ControlOpDispatchClaim::Claimed
        ))
    }

    fn read_control_op_row(
        r: &rusqlite::Row<'_>,
    ) -> rusqlite::Result<StoredShimControlOperationItem> {
        Ok(StoredShimControlOperationItem {
            op_id: r.get(0)?,
            sub_index: r.get(1)?,
            agent_id: r.get(2)?,
            shim_generation_id: r.get(3)?,
            shim_instance_id: r.get(4)?,
            rpc_key: r.get(5)?,
            rpc_id_num: r.get(6)?,
            method: r.get(7)?,
            target_field: r.get(8)?,
            target_value: r.get(9)?,
            request_payload: r.get(10)?,
            status: r.get(11)?,
            error_message: r.get(12)?,
            resolved_at_shim_seq: r.get::<_, i64>(13)?.max(0) as u64,
        })
    }

    /// Verifies that `(op_id, sub_index)` exists in `shim_control_operations` AND matches the
    /// complete `(agent_id, shim_generation_id, shim_instance_id, rpc_key)` identity tuple
    /// (`R44-02`). Returns `Ok(false)` when `(op_id, sub_index)` is missing or any column differs.
    pub fn verify_control_op_item_binding(
        &self,
        op_id: &str,
        sub_index: i64,
        agent_id: &str,
        shim_generation_id: Option<&str>,
        shim_instance_id: &str,
        rpc_key: &str,
    ) -> Result<bool, StoreError> {
        if op_id.trim().is_empty()
            || sub_index < 0
            || agent_id.trim().is_empty()
            || shim_instance_id.trim().is_empty()
            || rpc_key.trim().is_empty()
            || shim_generation_id.is_some_and(|g| g.trim().is_empty())
        {
            return Ok(false);
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let row: Option<(String, String, String, String)> = conn
            .query_row(
                "SELECT agent_id, shim_generation_id, shim_instance_id, rpc_key
                 FROM shim_control_operations
                 WHERE op_id = ?1 AND sub_index = ?2
                 LIMIT 1",
                params![op_id, sub_index],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        Ok(match row {
            Some((db_aid, db_gen, db_inst, db_rpc)) => {
                db_aid == agent_id
                    && db_inst == shim_instance_id
                    && db_rpc == rpc_key
                    && shim_generation_id.is_none_or(|g| db_gen == g)
            }
            None => false,
        })
    }

    /// Atomically settles a persisted `shim_control_operations` item (`applied` | `rejected` |
    /// `write_failed`) inside ONE `IMMEDIATE` SQLite transaction (`R37-01` / `R37-02` / `R38-02` /
    /// `R38-03` / `R38-04`).
    ///
    /// - On `status == "applied"`: commits confirmed `(target_field, target_value)` onto `agents`
    ///   ONLY when no strictly newer `rpc_id_num` for `(agent_id, target_field)` is already
    ///   `applied` (`R38-02`), and returns the next still-`reserved` sub-item of the same `op_id`
    ///   (if any) for crash-safe continuation (`R38-03`).
    /// - On `status == "rejected"` or `"write_failed"`: atomically transitions ALL subsequent
    ///   still-`reserved` sub-items (`sub_index > item.sub_index`) of the same `op_id` to
    ///   `'cancelled'` and deletes their unsent `shim_rpc_bindings` inside the SAME transaction
    ///   (`R38-03`).
    /// - Any SQLite error rolls back the ENTIRE transaction cleanly (`R38-04`).
    #[allow(clippy::too_many_arguments)]
    pub fn settle_shim_control_op_item(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        status: &str,
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<Option<ControlOpSettleOutcome>, StoreError> {
        self.settle_shim_control_op_item_inner(
            None,
            agent_id,
            shim_generation_id,
            shim_instance_id,
            rpc_key,
            status,
            error_message,
            resolved_at_shim_seq,
        )
    }

    /// Strictly settles a control operation sub-item ONLY when the complete 6-tuple
    /// `(op_id, sub_index, agent_id, shim_generation_id, shim_instance_id, rpc_key)` matches
    /// verbatim in `shim_control_operations` (`R44-02`).
    #[allow(clippy::too_many_arguments)]
    pub fn settle_shim_control_op_item_verified(
        &self,
        op_id: &str,
        sub_index: i64,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        status: &str,
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<Option<ControlOpSettleOutcome>, StoreError> {
        if op_id.trim().is_empty() || sub_index < 0 {
            return Ok(None);
        }
        self.settle_shim_control_op_item_inner(
            Some((op_id, sub_index)),
            agent_id,
            shim_generation_id,
            shim_instance_id,
            rpc_key,
            status,
            error_message,
            resolved_at_shim_seq,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn settle_shim_control_op_item_inner(
        &self,
        expected_op: Option<(&str, i64)>,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        status: &str,
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<Option<ControlOpSettleOutcome>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let row: Option<StoredShimControlOperationItem> =
            if let Some((exp_op_id, exp_sub_index)) = expected_op {
                tx.query_row(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                        rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                        status, error_message, resolved_at_shim_seq
                 FROM shim_control_operations
                 WHERE op_id = ?1
                   AND sub_index = ?2
                   AND agent_id = ?3
                   AND shim_generation_id = ?4
                   AND shim_instance_id = ?5
                   AND rpc_key = ?6
                 LIMIT 1",
                    params![
                        exp_op_id,
                        exp_sub_index,
                        agent_id,
                        shim_generation_id,
                        shim_instance_id,
                        rpc_key,
                    ],
                    Self::read_control_op_row,
                )
                .optional()?
            } else {
                tx.query_row(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                        rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                        status, error_message, resolved_at_shim_seq
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND rpc_key = ?4
                 LIMIT 1",
                    params![agent_id, shim_generation_id, shim_instance_id, rpc_key],
                    Self::read_control_op_row,
                )
                .optional()?
            };
        let Some(mut item) = row else {
            return Ok(None);
        };
        let now_str = if item.target_field.is_empty() {
            Utc::now().to_rfc3339()
        } else {
            Self::next_monotonic_field_timestamp_tx(&tx, agent_id, &[item.target_field.as_str()])?
        };
        let next_seq = item.resolved_at_shim_seq.max(resolved_at_shim_seq);
        tx.execute(
            "UPDATE shim_control_operations
             SET status = ?1,
                 error_message = ?2,
                 resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?3),
                 shim_response_reclaimed = CASE
                     WHEN status IN ('applied', 'rejected') AND ?1 IN ('applied', 'rejected')
                     THEN shim_response_reclaimed
                     ELSE 0
                 END,
                 updated_at = CASE
                     WHEN status IN ('applied', 'rejected', 'write_failed', 'cancelled')
                     THEN updated_at
                     ELSE ?4
                 END
             WHERE op_id = ?5 AND sub_index = ?6",
            params![
                status,
                error_message,
                next_seq as i64,
                now_str,
                item.op_id,
                item.sub_index,
            ],
        )?;
        if next_seq > 0 {
            tx.execute(
                "UPDATE shim_rpc_bindings
                 SET resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?5)
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND rpc_key = ?4",
                params![
                    agent_id,
                    shim_generation_id,
                    shim_instance_id,
                    rpc_key,
                    next_seq as i64,
                ],
            )?;
        }
        let mut applied_to_agent = false;
        let mut next_reserved_item = None;
        if status == "applied" {
            if !item.target_field.is_empty() {
                let item_op_seq: i64 = tx
                    .query_row(
                        "SELECT op_seq FROM shim_control_operations
                         WHERE op_id = ?1 AND sub_index = ?2",
                        params![item.op_id, item.sub_index],
                        |r| r.get(0),
                    )
                    .optional()?
                    .unwrap_or(0);
                let current_field_ver: i64 = tx
                    .query_row(
                        "SELECT version FROM agent_field_versions
                         WHERE agent_id = ?1 AND field = ?2",
                        params![agent_id, item.target_field],
                        |r| r.get(0),
                    )
                    .optional()?
                    .unwrap_or(0);
                let superseded_same_instance: bool = tx.query_row(
                    "SELECT EXISTS(
                        SELECT 1 FROM shim_control_operations
                        WHERE agent_id = ?1
                          AND shim_generation_id = ?2
                          AND shim_instance_id = ?3
                          AND target_field = ?4
                          AND status = 'applied'
                          AND rpc_id_num > ?5
                     )",
                    params![
                        agent_id,
                        shim_generation_id,
                        shim_instance_id,
                        item.target_field,
                        item.rpc_id_num,
                    ],
                    |r| r.get::<_, i64>(0),
                )? != 0;
                // R40-04: Cross-instance globally monotonic field version guard — an older physical
                // instance's delayed confirmation MUST still record `status = 'applied'` on its own
                // operation row, but MUST NEVER overwrite `agents.<field>` once a strictly newer
                // cross-instance operation (or local config write) has advanced `agent_field_versions`.
                let superseded_cross_instance = if item_op_seq > 0 {
                    current_field_ver >= item_op_seq
                } else {
                    current_field_ver > 0
                };
                if !superseded_same_instance && !superseded_cross_instance {
                    applied_to_agent = true;
                    match item.target_field.as_str() {
                        "mode" => {
                            if !item.target_value.is_empty() {
                                tx.execute(
                                    "UPDATE agents SET mode_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
                                    params![item.target_value, now_str, agent_id],
                                )?;
                            }
                        }
                        "model" => {
                            let model_val = (!item.target_value.is_empty())
                                .then_some(item.target_value.as_str());
                            tx.execute(
                                "UPDATE agents SET model = ?1, updated_at = ?2 WHERE agent_id = ?3",
                                params![model_val, now_str, agent_id],
                            )?;
                        }
                        "effort" => {
                            let eff_val = (!item.target_value.is_empty())
                                .then_some(item.target_value.as_str());
                            tx.execute(
                                "UPDATE agents SET effort_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
                                params![eff_val, now_str, agent_id],
                            )?;
                        }
                        "fast_mode" => {
                            let fm = if item.target_value == "true" || item.target_value == "1" {
                                1_i64
                            } else {
                                0_i64
                            };
                            tx.execute(
                                "UPDATE agents SET fast_mode = ?1, updated_at = ?2 WHERE agent_id = ?3",
                                params![fm, now_str, agent_id],
                            )?;
                        }
                        _ => {}
                    }
                    let committed_ver = if item_op_seq > 0 {
                        item_op_seq
                    } else {
                        Self::allocate_next_field_version_tx(&tx)?
                    };
                    Self::advance_agent_field_version_tx(
                        &tx,
                        agent_id,
                        &item.target_field,
                        committed_ver,
                        &now_str,
                        &item.op_id,
                    )?;
                }
            }
            next_reserved_item = tx
                .query_row(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE op_id = ?1
                       AND sub_index > ?2
                       AND status = 'reserved'
                     ORDER BY sub_index ASC
                     LIMIT 1",
                    params![item.op_id, item.sub_index],
                    Self::read_control_op_row,
                )
                .optional()?;
        } else if matches!(status, "rejected" | "write_failed" | "cancelled") {
            let cancel_reason = if error_message.trim().is_empty() {
                format!("cancelled after step {} failed ({status})", item.sub_index)
            } else {
                format!("cancelled after prior step failed: {error_message}")
            };
            let mut unsent_keys = Vec::new();
            {
                let mut stmt = tx.prepare(
                    "SELECT rpc_key FROM shim_control_operations
                     WHERE op_id = ?1 AND sub_index > ?2 AND status = 'reserved'",
                )?;
                let rows = stmt.query_map(params![item.op_id, item.sub_index], |r| {
                    r.get::<_, String>(0)
                })?;
                for k in rows {
                    unsent_keys.push(k?);
                }
            }
            if !unsent_keys.is_empty() {
                tx.execute(
                    "UPDATE shim_control_operations
                     SET status = 'cancelled',
                         error_message = ?2,
                         resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?3),
                         updated_at = ?4
                     WHERE op_id = ?1 AND sub_index > ?5 AND status = 'reserved'",
                    params![
                        item.op_id,
                        cancel_reason,
                        next_seq as i64,
                        now_str,
                        item.sub_index,
                    ],
                )?;
                for ukey in unsent_keys {
                    tx.execute(
                        "DELETE FROM shim_rpc_bindings
                         WHERE agent_id = ?1
                           AND shim_generation_id = ?2
                           AND shim_instance_id = ?3
                           AND rpc_key = ?4",
                        params![agent_id, shim_generation_id, shim_instance_id, ukey],
                    )?;
                }
            }
        }
        tx.commit()?;
        item.status = status.to_string();
        item.error_message = error_message.to_string();
        item.resolved_at_shim_seq = next_seq;
        Ok(Some(ControlOpSettleOutcome {
            item,
            applied_to_agent,
            next_reserved_item,
        }))
    }

    /// Cold-reattach recovery scan (`R38-03` / `R39-01` / `R39-02`): inspects all operations on
    /// `(agent_id, shim_generation_id, shim_instance_id)` that still have `'reserved'` or
    /// `'dispatched'` sub-items.
    /// - If any earlier sub-item failed with a non-superseded error (`rejected`, `write_failed`,
    ///   or non-superseded `cancelled`), atomically cancels remaining `'reserved'` sub-items and
    ///   cleans their unsent `shim_rpc_bindings`. (Superseded `'cancelled'` items do NOT abort
    ///   subsequent steps on distinct fields!)
    /// - Returns `(dispatched_items, resumable_reserved_items)` ordered by `rpc_id_num ASC,
    ///   sub_index ASC`, where `dispatched_items` allows physical-shim `dispatched_control_ids`
    ///   verification for crash-before-write recovery (`R39-02`), and `resumable_reserved_items`
    ///   lists the lowest-index `'reserved'` sub-item of each op that currently has no in-flight
    ///   `'dispatched'` item.
    pub fn reconcile_and_list_pending_shim_control_ops(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Result<
        (
            Vec<StoredShimControlOperationItem>,
            Vec<StoredShimControlOperationItem>,
        ),
        StoreError,
    > {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now_str = Utc::now().to_rfc3339();
        let mut op_ids = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT op_id
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND status IN ('reserved', 'dispatched')
                 GROUP BY op_id
                 ORDER BY MIN(rpc_id_num) ASC, MIN(sub_index) ASC",
            )?;
            let rows = stmt.query_map(
                params![agent_id, shim_generation_id, shim_instance_id],
                |r| r.get::<_, String>(0),
            )?;
            for row in rows {
                op_ids.push(row?);
            }
        }
        let mut dispatched = Vec::new();
        let mut resumable = Vec::new();
        for op_id in op_ids {
            let mut items = Vec::new();
            {
                let mut stmt = tx.prepare(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE op_id = ?1
                     ORDER BY sub_index ASC",
                )?;
                let rows = stmt.query_map(params![op_id], Self::read_control_op_row)?;
                for row in rows {
                    items.push(row?);
                }
            }
            let blocking_failure = items.iter().find(|i| {
                matches!(i.status.as_str(), "rejected" | "write_failed")
                    || (i.status == "cancelled"
                        && !i.error_message.starts_with(CONTROL_OP_SUPERSEDED_PREFIX))
            });
            if let Some(failed) = blocking_failure {
                let cancel_reason = if failed.error_message.trim().is_empty() {
                    format!(
                        "cancelled after step {} failed ({})",
                        failed.sub_index, failed.status
                    )
                } else {
                    format!(
                        "cancelled after prior step failed: {}",
                        failed.error_message
                    )
                };
                for rem in items.iter().filter(|i| i.status == "reserved") {
                    tx.execute(
                        "UPDATE shim_control_operations
                         SET status = 'cancelled', error_message = ?2, updated_at = ?3
                         WHERE op_id = ?1 AND sub_index = ?4 AND status = 'reserved'",
                        params![rem.op_id, cancel_reason, now_str, rem.sub_index],
                    )?;
                    tx.execute(
                        "DELETE FROM shim_rpc_bindings
                         WHERE agent_id = ?1
                           AND shim_generation_id = ?2
                           AND shim_instance_id = ?3
                           AND rpc_key = ?4",
                        params![agent_id, shim_generation_id, shim_instance_id, rem.rpc_key],
                    )?;
                }
                for disp in items.into_iter().filter(|i| i.status == "dispatched") {
                    dispatched.push(disp);
                }
            } else {
                let mut has_dispatched = false;
                let mut first_reserved = None;
                for item in items {
                    if item.status == "dispatched" {
                        has_dispatched = true;
                        dispatched.push(item);
                    } else if item.status == "reserved" && first_reserved.is_none() {
                        first_reserved = Some(item);
                    }
                }
                if !has_dispatched && let Some(next_res) = first_reserved {
                    resumable.push(next_res);
                }
            }
        }
        tx.commit()?;
        Ok((dispatched, resumable))
    }

    /// Cold-reattach recovery scan returning resumable `'reserved'` sub-items (`R38-03`).
    pub fn reconcile_and_list_resumable_shim_control_ops(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Result<Vec<StoredShimControlOperationItem>, StoreError> {
        let (_, resumable) = self.reconcile_and_list_pending_shim_control_ops(
            agent_id,
            shim_generation_id,
            shim_instance_id,
        )?;
        Ok(resumable)
    }

    /// Terminates all still-pending (`'dispatched'` -> `'write_failed'`, `'reserved'` ->
    /// `'cancelled'`) control operations when the supervised child process genuinely exits so no
    /// operation hangs indefinitely in `'dispatched'` / `'reserved'` (`R38-03`).
    pub fn fail_pending_shim_control_ops_on_exit(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<usize, StoreError> {
        self.fail_pending_shim_control_ops_on_exit_excluding(
            agent_id,
            shim_generation_id,
            shim_instance_id,
            &[],
            error_message,
            resolved_at_shim_seq,
        )
    }

    /// Same as [`Self::fail_pending_shim_control_ops_on_exit`], while strictly preserving any
    /// `'dispatched'` row whose `rpc_key` is protected by an unsettled `R39-04` peer-confirmed
    /// settlement handoff record (`excluded_rpc_keys`).
    pub fn fail_pending_shim_control_ops_on_exit_excluding(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        excluded_rpc_keys: &[String],
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<usize, StoreError> {
        let insp = self.inspect_control_settlement_handoff(Some(agent_id));
        if insp.had_io_error {
            // R40-05 fail-closed: never overwrite pending control ops to `write_failed` while
            // any DB-bound control-settlement handoff file is unreadable or errored.
            return Ok(0);
        }
        let mut excluded: std::collections::HashSet<String> = excluded_rpc_keys
            .iter()
            .map(|k| k.trim().to_string())
            .filter(|k| !k.is_empty())
            .collect();
        for rec in insp.records {
            if rec.shim_generation_id.trim() == shim_generation_id.trim()
                && rec.shim_instance_id.trim() == shim_instance_id.trim()
                && !rec.rpc_key.trim().is_empty()
            {
                excluded.insert(rec.rpc_key.trim().to_string());
            }
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now_str = Utc::now().to_rfc3339();
        let mut dispatched_targets: Vec<(String, i64)> = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT op_id, sub_index, rpc_key
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND status = 'dispatched'",
            )?;
            let rows = stmt.query_map(
                params![agent_id, shim_generation_id, shim_instance_id],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, i64>(1)?,
                        r.get::<_, String>(2)?,
                    ))
                },
            )?;
            for row in rows {
                let (oid, sidx, rkey) = row?;
                if !excluded.contains(rkey.trim()) {
                    dispatched_targets.push((oid, sidx));
                }
            }
        }
        let mut c1 = 0usize;
        for (oid, sidx) in dispatched_targets {
            c1 += tx.execute(
                "UPDATE shim_control_operations
                 SET status = 'write_failed',
                     error_message = ?3,
                     resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?4),
                     updated_at = ?5
                 WHERE op_id = ?1 AND sub_index = ?2 AND status = 'dispatched'",
                params![
                    oid,
                    sidx,
                    error_message,
                    resolved_at_shim_seq as i64,
                    now_str,
                ],
            )?;
        }
        let mut reserved_keys = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT rpc_key
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND status = 'reserved'",
            )?;
            let rows = stmt.query_map(
                params![agent_id, shim_generation_id, shim_instance_id],
                |r| r.get::<_, String>(0),
            )?;
            for row in rows {
                reserved_keys.push(row?);
            }
        }
        let cancel_msg = format!("cancelled because child process exited: {error_message}");
        let c2 = tx.execute(
            "UPDATE shim_control_operations
             SET status = 'cancelled',
                 error_message = ?4,
                 resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?5),
                 updated_at = ?6
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3
               AND status = 'reserved'",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                cancel_msg,
                resolved_at_shim_seq as i64,
                now_str,
            ],
        )?;
        for ukey in reserved_keys {
            tx.execute(
                "DELETE FROM shim_rpc_bindings
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND rpc_key = ?4",
                params![agent_id, shim_generation_id, shim_instance_id, ukey],
            )?;
        }
        tx.commit()?;
        Ok(c1 + c2)
    }

    /// Converges all pending control operations belonging to confirmed-dead physical shim
    /// instances of `agent_id` (`R39-03` / `R39-04`):
    /// - Optionally skips a currently live `(keep_sgen, keep_inst)` instance when replacing a
    ///   prior generation.
    /// - Strictly preserves any `'dispatched'` item whose `(shim_generation_id, shim_instance_id,
    ///   rpc_key)` is protected by an unsettled `R39-04` handoff record (`excluded_keys`).
    /// - Transitions all other `'dispatched'` -> `'write_failed'` and `'reserved'` -> `'cancelled'`
    ///   (deleting unsent `shim_rpc_bindings`).
    pub fn fail_pending_shim_control_ops_for_dead_agent(
        &self,
        agent_id: &str,
        keep_gen_inst: Option<(&str, &str)>,
        excluded_keys: &[(String, String, String)],
        error_message: &str,
    ) -> Result<usize, StoreError> {
        let excluded: std::collections::HashSet<(&str, &str, &str)> = excluded_keys
            .iter()
            .map(|(g, i, k)| (g.trim(), i.trim(), k.trim()))
            .collect();
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now_str = Utc::now().to_rfc3339();
        let mut dispatched_targets: Vec<(String, i64)> = Vec::new();
        let mut reserved_targets: Vec<(String, i64, String, String, String)> = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT op_id, sub_index, shim_generation_id, shim_instance_id, rpc_key, status
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND status IN ('dispatched', 'reserved')",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, String>(5)?,
                ))
            })?;
            for row in rows {
                let (oid, sidx, sgen, sinst, rkey, status) = row?;
                if let Some((kg, ki)) = keep_gen_inst
                    && sgen == kg
                    && sinst == ki
                {
                    continue;
                }
                if status == "dispatched" {
                    if !excluded.contains(&(sgen.trim(), sinst.trim(), rkey.trim())) {
                        dispatched_targets.push((oid, sidx));
                    }
                } else if status == "reserved" {
                    reserved_targets.push((oid, sidx, sgen, sinst, rkey));
                }
            }
        }
        let mut changed = 0usize;
        for (oid, sidx) in dispatched_targets {
            changed += tx.execute(
                "UPDATE shim_control_operations
                 SET status = 'write_failed',
                     error_message = ?3,
                     updated_at = ?4
                 WHERE op_id = ?1 AND sub_index = ?2 AND status = 'dispatched'",
                params![oid, sidx, error_message, now_str],
            )?;
        }
        let cancel_msg = format!("cancelled because child process exited: {error_message}");
        for (oid, sidx, sgen, sinst, rkey) in reserved_targets {
            changed += tx.execute(
                "UPDATE shim_control_operations
                 SET status = 'cancelled',
                     error_message = ?3,
                     updated_at = ?4
                 WHERE op_id = ?1 AND sub_index = ?2 AND status = 'reserved'",
                params![oid, sidx, cancel_msg, now_str],
            )?;
            tx.execute(
                "DELETE FROM shim_rpc_bindings
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND rpc_key = ?4",
                params![agent_id, sgen, sinst, rkey],
            )?;
        }
        tx.commit()?;
        Ok(changed)
    }

    /// Lists terminal (`applied` / `rejected`) control operation items whose shim-side `0600`
    /// control-response ledger has not yet been confirmed reclaimed (`shim_response_reclaimed = 0`)
    /// (`R41-04`).
    pub fn list_unreclaimed_settled_control_ops(
        &self,
        agent_id: Option<&str>,
        shim_instance_id: Option<&str>,
    ) -> Result<Vec<StoredShimControlOperationItem>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut out = Vec::new();
        match (agent_id, shim_instance_id) {
            (Some(aid), Some(sinst)) => {
                let mut stmt = conn.prepare(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE agent_id = ?1
                       AND shim_instance_id = ?2
                       AND status IN ('applied', 'rejected')
                       AND shim_response_reclaimed = 0
                     ORDER BY op_seq ASC, sub_index ASC",
                )?;
                for row in stmt.query_map(params![aid, sinst], Self::read_control_op_row)? {
                    out.push(row?);
                }
            }
            (Some(aid), None) => {
                let mut stmt = conn.prepare(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE agent_id = ?1
                       AND status IN ('applied', 'rejected')
                       AND shim_response_reclaimed = 0
                     ORDER BY op_seq ASC, sub_index ASC",
                )?;
                for row in stmt.query_map(params![aid], Self::read_control_op_row)? {
                    out.push(row?);
                }
            }
            (None, Some(sinst)) => {
                let mut stmt = conn.prepare(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE shim_instance_id = ?1
                       AND status IN ('applied', 'rejected')
                       AND shim_response_reclaimed = 0
                     ORDER BY op_seq ASC, sub_index ASC",
                )?;
                for row in stmt.query_map(params![sinst], Self::read_control_op_row)? {
                    out.push(row?);
                }
            }
            (None, None) => {
                let mut stmt = conn.prepare(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE status IN ('applied', 'rejected')
                       AND shim_response_reclaimed = 0
                     ORDER BY op_seq ASC, sub_index ASC",
                )?;
                for row in stmt.query_map([], Self::read_control_op_row)? {
                    out.push(row?);
                }
            }
        }
        Ok(out)
    }

    /// Lists all `rpc_key`s for `shim_instance_id` that have already reached a peer-confirmed
    /// terminal status (`applied` / `rejected`) in SQLite (`R41-04`).
    pub fn list_settled_control_rpc_keys_for_instance(
        &self,
        agent_id: Option<&str>,
        shim_instance_id: &str,
    ) -> Result<std::collections::HashSet<String>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut out = std::collections::HashSet::new();
        if let Some(aid) = agent_id {
            let mut stmt = conn.prepare(
                "SELECT rpc_key
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND shim_instance_id = ?2
                   AND status IN ('applied', 'rejected')",
            )?;
            for row in stmt.query_map(params![aid, shim_instance_id], |r| r.get::<_, String>(0))? {
                let k = row?;
                if !k.trim().is_empty() {
                    out.insert(k);
                }
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT rpc_key
                 FROM shim_control_operations
                 WHERE shim_instance_id = ?1
                   AND status IN ('applied', 'rejected')",
            )?;
            for row in stmt.query_map(params![shim_instance_id], |r| r.get::<_, String>(0))? {
                let k = row?;
                if !k.trim().is_empty() {
                    out.insert(k);
                }
            }
        }
        Ok(out)
    }

    /// Marks specific settled `(agent_id, shim_instance_id, rpc_key)` control operations as
    /// confirmed reclaimed on the shim side (`shim_response_reclaimed = 1`; `R41-04`).
    pub fn mark_shim_control_responses_reclaimed(
        &self,
        agent_id: &str,
        shim_instance_id: &str,
        rpc_keys: &[String],
    ) -> Result<usize, StoreError> {
        if rpc_keys.is_empty() {
            return Ok(0);
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut changed = 0usize;
        for key in rpc_keys {
            let trimmed = key.trim();
            if trimmed.is_empty() {
                continue;
            }
            changed += tx.execute(
                "UPDATE shim_control_operations
                 SET shim_response_reclaimed = 1
                 WHERE agent_id = ?1
                   AND shim_instance_id = ?2
                   AND rpc_key = ?3
                   AND status IN ('applied', 'rejected')
                   AND shim_response_reclaimed = 0",
                params![agent_id, shim_instance_id, trimmed],
            )?;
        }
        tx.commit()?;
        Ok(changed)
    }

    /// Marks all settled (`applied` / `rejected`) control operations for `(agent_id, shim_instance_id)`
    /// as reclaimed (`shim_response_reclaimed = 1`) once zero response ledger files remain on disk
    /// for that dead physical instance (`R41-04`).
    pub fn mark_all_settled_shim_control_responses_reclaimed(
        &self,
        agent_id: &str,
        shim_instance_id: &str,
    ) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let changed = conn.execute(
            "UPDATE shim_control_operations
             SET shim_response_reclaimed = 1
             WHERE agent_id = ?1
               AND shim_instance_id = ?2
               AND status IN ('applied', 'rejected')
               AND shim_response_reclaimed = 0",
            params![agent_id, shim_instance_id],
        )?;
        Ok(changed)
    }

    /// Derives the DB-isolated `0600` primary control-settlement handoff log path
    /// (`<db_path>.control-settlement.jsonl`) for `R39-04` / `R40-05` / `R41-05`. Returns `None`
    /// for pure in-memory DBs.
    pub fn control_settlement_handoff_path(&self) -> Option<std::path::PathBuf> {
        let p = self.db_path.as_deref()?;
        let mut os = p.as_os_str().to_os_string();
        os.push(".control-settlement.jsonl");
        Some(std::path::PathBuf::from(os))
    }

    fn sha256_hex_handoff_digest(digest: [u8; 32]) -> String {
        let mut hex = String::with_capacity(64);
        for b in digest {
            use std::fmt::Write as _;
            let _ = write!(hex, "{b:02x}");
        }
        hex
    }

    fn sha256_hex_handoff(data: &[u8]) -> String {
        use sha2::Digest as _;
        Self::sha256_hex_handoff_digest(sha2::Sha256::digest(data).into())
    }

    /// Serializes `records` plus a mandatory trailing self-seal frame into a single atomic JSONL
    /// payload (`R42-03`). Eliminates the two-file `.seal` split-brain commit window.
    fn encode_self_sealed_control_handoff_jsonl(
        records: &[DurableControlSettlementRecord],
    ) -> std::io::Result<String> {
        #[derive(Serialize)]
        #[serde(tag = "kind", rename_all = "snake_case")]
        enum FrameRef<'a> {
            Record {
                record: &'a DurableControlSettlementRecord,
            },
            Seal {
                version: u32,
                record_count: u64,
                payload_bytes: u64,
                payload_sha256: &'a str,
            },
        }
        if records.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "cannot encode empty self-sealed control-settlement handoff",
            ));
        }
        let mut payload = String::new();
        for rec in records {
            let line = serde_json::to_string(&FrameRef::Record { record: rec }).map_err(|e| {
                std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    format!("serialize control-settlement handoff record failed: {e}"),
                )
            })?;
            payload.push_str(&line);
            payload.push('\n');
        }
        let payload_bytes = payload.len() as u64;
        let payload_sha256 = Self::sha256_hex_handoff(payload.as_bytes());
        let seal_line = serde_json::to_string(&FrameRef::Seal {
            version: 1,
            record_count: records.len() as u64,
            payload_bytes,
            payload_sha256: &payload_sha256,
        })
        .map_err(|e| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("serialize control-settlement handoff self-seal failed: {e}"),
            )
        })?;
        payload.push_str(&seal_line);
        payload.push('\n');
        Ok(payload)
    }

    fn parse_control_handoff_jsonl_bytes(
        bytes: &[u8],
    ) -> std::io::Result<Vec<DurableControlSettlementRecord>> {
        use sha2::Digest as _;
        #[derive(Deserialize)]
        #[serde(tag = "kind", rename_all = "snake_case")]
        enum FrameOwned {
            Record {
                record: DurableControlSettlementRecord,
            },
            Seal {
                version: u32,
                record_count: u64,
                payload_bytes: u64,
                payload_sha256: String,
            },
        }
        if bytes.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "existing control-settlement handoff file is 0 bytes (truncated)",
            ));
        }
        if !bytes.ends_with(b"\n") {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "control-settlement handoff missing trailing newline (truncated)",
            ));
        }
        let lines: Vec<&[u8]> = bytes.split_inclusive(|&b| b == b'\n').collect();
        if lines.len() < 2 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "control-settlement handoff missing trailing seal frame or records",
            ));
        }
        let last_idx = lines.len() - 1;
        let mut out = Vec::with_capacity(last_idx);
        let mut actual_payload_bytes: u64 = 0;
        let mut payload_hasher = sha2::Sha256::new();
        for (idx, line_bytes) in lines.iter().enumerate() {
            let line_str = std::str::from_utf8(line_bytes).map_err(|e| {
                std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    format!("invalid utf8 in control-settlement handoff: {e}"),
                )
            })?;
            let Some(body) = line_str.strip_suffix('\n') else {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "control-settlement handoff line missing newline",
                ));
            };
            if body.trim().is_empty() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "unexpected empty line in control-settlement handoff",
                ));
            }
            let frame: FrameOwned = serde_json::from_str(body).map_err(|e| {
                std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    format!("corrupt control-settlement handoff frame: {e}"),
                )
            })?;
            if idx < last_idx {
                match frame {
                    FrameOwned::Record { record } => {
                        if record.version != 1
                            || record.agent_id.trim().is_empty()
                            || record.shim_generation_id.trim().is_empty()
                            || record.shim_instance_id.trim().is_empty()
                            || record.op_id.trim().is_empty()
                            || record.sub_index < 0
                            || record.rpc_key.trim().is_empty()
                            || !matches!(
                                record.status.as_str(),
                                "applied" | "rejected" | "write_failed" | "cancelled"
                            )
                        {
                            return Err(std::io::Error::new(
                                std::io::ErrorKind::InvalidData,
                                "invalid control-settlement handoff record fields",
                            ));
                        }
                        actual_payload_bytes =
                            actual_payload_bytes.saturating_add(line_bytes.len() as u64);
                        payload_hasher.update(line_bytes);
                        out.push(record);
                    }
                    FrameOwned::Seal { .. } => {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "unexpected mid-file seal frame in control-settlement handoff",
                        ));
                    }
                }
            } else {
                match frame {
                    FrameOwned::Seal {
                        version,
                        record_count,
                        payload_bytes,
                        payload_sha256,
                    } => {
                        let actual_sha = Self::sha256_hex_handoff_digest(
                            payload_hasher.clone().finalize().into(),
                        );
                        if version != 1
                            || record_count == 0
                            || record_count != out.len() as u64
                            || payload_bytes == 0
                            || payload_bytes != actual_payload_bytes
                            || payload_sha256.len() != 64
                            || payload_sha256 != actual_sha
                        {
                            return Err(std::io::Error::new(
                                std::io::ErrorKind::InvalidData,
                                "control-settlement handoff self-seal mismatch (truncated or modified)",
                            ));
                        }
                    }
                    FrameOwned::Record { .. } => {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "control-settlement handoff missing trailing seal frame",
                        ));
                    }
                }
            }
        }
        if out.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "existing control-settlement handoff has 0 valid records (truncated)",
            ));
        }
        Ok(out)
    }

    /// Legacy (pre-R42) companion `0600` integrity seal path (`<handoff_path>.seal`), retained
    /// solely for strict upgrade verification, atomic migration, and orphaned-seal fail-closed
    /// protection (`R43-02`). New writes NEVER create `.seal` files.
    pub fn legacy_control_settlement_seal_path(path: &Path) -> std::path::PathBuf {
        let mut os = path.as_os_str().to_os_string();
        os.push(".seal");
        std::path::PathBuf::from(os)
    }

    fn read_legacy_control_handoff_seal_strict(
        seal_path: &Path,
    ) -> std::io::Result<(u64, u64, String)> {
        #[derive(Deserialize)]
        struct LegacySealOwned {
            version: u32,
            record_count: u64,
            byte_len: u64,
            sha256: String,
        }
        let meta = std::fs::symlink_metadata(seal_path)?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "legacy control-settlement seal path is symlink or non-file",
            ));
        }
        let raw = std::fs::read_to_string(seal_path)?;
        let seal: LegacySealOwned = serde_json::from_str(raw.trim()).map_err(|e| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("corrupt legacy control-settlement seal: {e}"),
            )
        })?;
        if seal.version != 1
            || seal.record_count == 0
            || seal.byte_len == 0
            || seal.sha256.len() != 64
            || !seal.sha256.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "invalid legacy control-settlement seal fields",
            ));
        }
        Ok((seal.record_count, seal.byte_len, seal.sha256))
    }

    fn parse_legacy_raw_control_handoff_jsonl_bytes(
        bytes: &[u8],
    ) -> std::io::Result<Vec<DurableControlSettlementRecord>> {
        if bytes.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "existing legacy control-settlement handoff file is 0 bytes (truncated)",
            ));
        }
        if !bytes.ends_with(b"\n") {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "legacy control-settlement handoff missing trailing newline (truncated)",
            ));
        }
        let raw = std::str::from_utf8(bytes).map_err(|e| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("invalid utf8 in legacy control-settlement handoff: {e}"),
            )
        })?;
        let mut out = Vec::new();
        for line in raw.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "unexpected empty line in legacy control-settlement handoff",
                ));
            }
            let rec: DurableControlSettlementRecord =
                serde_json::from_str(trimmed).map_err(|e| {
                    std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        format!("corrupt legacy control-settlement handoff record: {e}"),
                    )
                })?;
            if rec.version != 1
                || rec.agent_id.trim().is_empty()
                || rec.shim_generation_id.trim().is_empty()
                || rec.shim_instance_id.trim().is_empty()
                || rec.op_id.trim().is_empty()
                || rec.sub_index < 0
                || rec.rpc_key.trim().is_empty()
                || !matches!(
                    rec.status.as_str(),
                    "applied" | "rejected" | "write_failed" | "cancelled"
                )
            {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "invalid legacy control-settlement handoff record fields",
                ));
            }
            out.push(rec);
        }
        if out.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "existing legacy control-settlement handoff has 0 valid records (truncated)",
            ));
        }
        Ok(out)
    }

    /// Strictly verifies EVERY handoff record's complete 6-tuple identity
    /// `(agent_id, shim_generation_id, shim_instance_id, op_id, sub_index, rpc_key)` against
    /// `shim_control_operations` BEFORE migrating any legacy pair OR settling any SQLite row
    /// (`R44-02`). Missing `(op_id, sub_index)` or any column mismatch fails closed!
    fn verify_handoff_db_bindings(
        &self,
        records: &[DurableControlSettlementRecord],
    ) -> std::io::Result<()> {
        let conn = self.conn.lock().map_err(|_| {
            std::io::Error::other("sqlite connection lock poisoned during handoff binding check")
        })?;
        for rec in records {
            if rec.sub_index < 0
                || rec.agent_id.trim().is_empty()
                || rec.shim_generation_id.trim().is_empty()
                || rec.shim_instance_id.trim().is_empty()
                || rec.op_id.trim().is_empty()
                || rec.rpc_key.trim().is_empty()
            {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "control-settlement handoff record missing required 6-tuple identity fields",
                ));
            }
            let row: Option<(String, String, String, String)> = conn
                .query_row(
                    "SELECT agent_id, shim_generation_id, shim_instance_id, rpc_key
                     FROM shim_control_operations
                     WHERE op_id = ?1 AND sub_index = ?2
                     LIMIT 1",
                    params![rec.op_id, rec.sub_index],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .optional()
                .map_err(|e| std::io::Error::other(format!("handoff binding query failed: {e}")))?;
            match row {
                Some((db_aid, db_gen, db_inst, db_rpc))
                    if db_aid == rec.agent_id
                        && db_gen == rec.shim_generation_id
                        && db_inst == rec.shim_instance_id
                        && db_rpc == rec.rpc_key => {}
                Some(_) => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "control-settlement handoff record 6-tuple binding mismatch",
                    ));
                }
                None => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "control-settlement handoff record references unknown (op_id, sub_index)",
                    ));
                }
            }
        }
        Ok(())
    }

    fn control_settlement_spill_path(db_path: &Path) -> std::path::PathBuf {
        let mut os = db_path.as_os_str().to_os_string();
        os.push(format!(
            ".control-settlement.spill-{}.jsonl",
            uuid::Uuid::new_v4().simple()
        ));
        std::path::PathBuf::from(os)
    }

    /// Discovers ALL DB-isolated handoff files (primary `<db>.control-settlement.jsonl` plus any
    /// overflow `<db>.control-settlement.spill-*.jsonl`, AND any legacy orphaned `.jsonl.seal`
    /// files whose data file is temporarily missing, ignoring `.tmp.` staging files) (`R40-05` /
    /// `R41-05` / `R42-03` / `R43-02`).
    fn list_control_handoff_files_unlocked(
        db_path: &Path,
    ) -> std::io::Result<Vec<std::path::PathBuf>> {
        let Some(parent) = db_path.parent() else {
            return Ok(Vec::new());
        };
        let Some(db_name) = db_path.file_name().and_then(|n| n.to_str()) else {
            return Ok(Vec::new());
        };
        let primary_name = format!("{db_name}.control-settlement.jsonl");
        let spill_prefix = format!("{db_name}.control-settlement.spill-");
        let entries = match std::fs::read_dir(parent) {
            Ok(it) => it,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(e),
        };
        let mut primary = None;
        let mut spills = std::collections::BTreeSet::new();
        for entry_res in entries {
            let entry = entry_res?;
            let name = entry.file_name();
            let Some(name_str) = name.to_str() else {
                continue;
            };
            if name_str.contains(".tmp.") {
                continue;
            }
            let logical_name = name_str.strip_suffix(".seal").unwrap_or(name_str);
            if logical_name == primary_name {
                primary = Some(parent.join(logical_name));
            } else if logical_name.starts_with(&spill_prefix) && logical_name.ends_with(".jsonl") {
                spills.insert(parent.join(logical_name));
            }
        }
        let mut out = Vec::new();
        if let Some(p) = primary {
            out.push(p);
        }
        out.extend(spills);
        Ok(out)
    }

    /// Strictly reads and verifies a single `0600` handoff file (`R40-05` / `R41-05` / `R42-03` /
    /// `R43-02`). Handles BOTH current single-file self-sealed JSONL and legacy Round 42 `(raw
    /// JSONL + 0600 .seal)` upgrade pairs:
    /// - Data absent & `.seal` absent -> `Ok(Vec::new())`
    /// - Data absent & `.seal` present (orphaned legacy `.seal`) -> `Err` (fail-closed!)
    /// - Data present & `.seal` absent -> strict single-file self-sealed verification
    /// - Data present & `.seal` present -> if data is already valid self-sealed JSONL (interrupted
    ///   migration tail), removes stale `.seal` and returns records; otherwise strictly verifies
    ///   legacy `.seal`, raw JSONL records, and SQLite operation/instance bindings, then atomically
    ///   migrates via `tmp + sync_all + rename(tmp -> data)` and unlinks `.seal`!
    fn read_control_handoff_file_strict_with_store(
        &self,
        path: &Path,
    ) -> std::io::Result<Vec<DurableControlSettlementRecord>> {
        let seal_path = Self::legacy_control_settlement_seal_path(path);
        let seal_exists = match std::fs::symlink_metadata(&seal_path) {
            Ok(_) => true,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
            Err(e) => return Err(e),
        };
        let meta = match std::fs::symlink_metadata(path) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                if seal_exists {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "legacy sealed control-settlement handoff file is missing (orphaned .seal)",
                    ));
                }
                return Ok(Vec::new());
            }
            Err(e) => return Err(e),
        };
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "control-settlement handoff path is symlink or non-file",
            ));
        }
        let bytes = std::fs::read(path)?;
        if !seal_exists {
            let records = Self::parse_control_handoff_jsonl_bytes(&bytes)?;
            self.verify_handoff_db_bindings(&records)?;
            return Ok(records);
        }
        // Both `path` and legacy `.seal` exist:
        // (1) Interrupted migration where `rename(tmp -> path)` already committed valid
        //     self-sealed JSONL before `remove_file(seal)` ran -> verify 6-tuple DB bindings AND
        //     propagate any non-`NotFound` `.seal` deletion failure (`R44-02` / `R44-04`) so the
        //     self-sealed data file is NEVER deleted ahead of an unremovable `.seal`!
        if let Ok(records) = Self::parse_control_handoff_jsonl_bytes(&bytes) {
            self.verify_handoff_db_bindings(&records)?;
            match std::fs::remove_file(&seal_path) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
            #[cfg(unix)]
            if let Some(parent) = seal_path.parent()
                && let Ok(dir) = std::fs::File::open(parent)
            {
                let _ = dir.sync_all();
            }
            return Ok(records);
        }
        // (2) Authentic legacy Round 42 `(raw JSONL + 0600 .seal)` pair: verify `.seal`, raw
        //     records, SHA-256/count/len (or legal forward-append prefix WITH exact prefix record
        //     count `R44-03`), and complete 6-tuple DB bindings (`R44-02`) BEFORE atomically
        //     migrating to single-file self-sealed JSONL!
        let (seal_count, seal_len, seal_sha) =
            Self::read_legacy_control_handoff_seal_strict(&seal_path)?;
        let records = Self::parse_legacy_raw_control_handoff_jsonl_bytes(&bytes)?;
        let actual_len = bytes.len() as u64;
        let actual_count = records.len() as u64;
        let actual_sha = Self::sha256_hex_handoff(&bytes);
        let exact_match = actual_len == seal_len
            && actual_count == seal_count
            && actual_sha.eq_ignore_ascii_case(&seal_sha);
        let forward_append_match = !exact_match
            && actual_len > seal_len
            && actual_count > seal_count
            && usize::try_from(seal_len).ok().is_some_and(|prefix_len| {
                bytes.get(..prefix_len).is_some_and(|prefix| {
                    prefix.ends_with(b"\n")
                        && Self::sha256_hex_handoff(prefix).eq_ignore_ascii_case(&seal_sha)
                        && Self::parse_legacy_raw_control_handoff_jsonl_bytes(prefix)
                            .is_ok_and(|prefix_recs| prefix_recs.len() as u64 == seal_count)
                })
            });
        if !exact_match && !forward_append_match {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "legacy control-settlement handoff seal mismatch (truncated or modified)",
            ));
        }
        self.verify_handoff_db_bindings(&records)?;
        Self::write_control_handoff_records_unlocked(path, &records)?;
        match std::fs::remove_file(&seal_path) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        #[cfg(unix)]
        if let Some(parent) = seal_path.parent()
            && let Ok(dir) = std::fs::File::open(parent)
        {
            let _ = dir.sync_all();
        }
        Ok(records)
    }

    fn merge_handoff_record(
        records: &mut Vec<DurableControlSettlementRecord>,
        rec: DurableControlSettlementRecord,
    ) {
        if let Some(existing) = records.iter_mut().find(|r| {
            r.agent_id == rec.agent_id
                && r.shim_generation_id == rec.shim_generation_id
                && r.shim_instance_id == rec.shim_instance_id
                && r.op_id == rec.op_id
                && r.sub_index == rec.sub_index
                && r.rpc_key == rec.rpc_key
        }) {
            existing.frame_seq = existing.frame_seq.max(rec.frame_seq);
            if !rec.target_field.is_empty() {
                existing.target_field = rec.target_field;
                existing.target_value = rec.target_value;
            }
            existing.status = rec.status;
            existing.error_message = rec.error_message;
        } else {
            records.push(rec);
        }
    }

    /// Atomically writes a single-file `0600` self-sealed control-settlement handoff file via ONE
    /// POSIX `rename` (`tmp + sync_all + rename + dir sync_all`), or removes `legacy_seal` FIRST
    /// and ONLY THEN removes `path` when `records` is empty (`R42-03` / `R44-04`). Leaves the
    /// prior file 100% intact if `.seal` removal or atomic replace fails.
    fn write_control_handoff_records_unlocked(
        path: &Path,
        records: &[DurableControlSettlementRecord],
    ) -> std::io::Result<()> {
        if let Ok(meta) = std::fs::symlink_metadata(path)
            && (meta.file_type().is_symlink() || !meta.is_file())
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "refusing symlink or non-file control-settlement handoff path",
            ));
        }
        if records.is_empty() {
            // R44-04: ALWAYS unlink & durably sync any legacy `.seal` BEFORE deleting `path` so
            // a transient `.seal` removal error can NEVER create a self-inflicted orphaned `.seal`.
            let legacy_seal = Self::legacy_control_settlement_seal_path(path);
            match std::fs::remove_file(&legacy_seal) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
            #[cfg(unix)]
            if let Some(parent) = legacy_seal.parent()
                && let Ok(dir) = std::fs::File::open(parent)
            {
                let _ = dir.sync_all();
            }
            match std::fs::remove_file(path) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
            #[cfg(unix)]
            if let Some(parent) = path.parent()
                && let Ok(dir) = std::fs::File::open(parent)
            {
                let _ = dir.sync_all();
            }
            return Ok(());
        }
        let encoded = Self::encode_self_sealed_control_handoff_jsonl(records)?;
        let mut tmp_os = path.as_os_str().to_os_string();
        tmp_os.push(format!(
            ".tmp.{}.{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let tmp_path = std::path::PathBuf::from(tmp_os);
        let mut opts = std::fs::OpenOptions::new();
        opts.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts.open(&tmp_path)?;
        use std::io::Write as _;
        if let Err(err) = file
            .write_all(encoded.as_bytes())
            .and_then(|()| file.sync_all())
        {
            drop(file);
            let _ = std::fs::remove_file(&tmp_path);
            return Err(err);
        }
        drop(file);
        if let Err(err) = std::fs::rename(&tmp_path, path) {
            let _ = std::fs::remove_file(&tmp_path);
            return Err(err);
        }
        #[cfg(unix)]
        if let Some(parent) = path.parent()
            && let Ok(dir) = std::fs::File::open(parent)
        {
            let _ = dir.sync_all();
        }
        Ok(())
    }

    /// Persists a peer-confirmed control settlement handoff record into a single-file `0600`
    /// POSIX-atomic self-sealed JSONL file (`R39-04` / `R40-05` / `R41-05` / `R42-03`):
    /// - When `<db_path>.control-settlement.jsonl` is absent or strictly valid self-sealed JSONL,
    ///   merges `rec` and commits via one atomic `tmp + sync_all + rename`.
    /// - When the primary file is unreadable (`chmod 000`), 0-byte truncated, corrupt, symlinked,
    ///   or cannot be atomically replaced, NEVER touches/truncates/unlinks it — instead updates an
    ///   existing healthy `.spill-*.jsonl` atomically or creates a fresh isolated `0600`
    ///   self-sealed `<db_path>.control-settlement.spill-<uuid>.jsonl`!
    pub fn persist_control_settlement_handoff(
        &self,
        rec: &DurableControlSettlementRecord,
    ) -> Result<(), StoreError> {
        let Some(db_path) = self.db_path.as_deref() else {
            return Ok(());
        };
        let Some(primary_path) = self.control_settlement_handoff_path() else {
            return Ok(());
        };
        let _guard = self
            .control_handoff_io_lock
            .lock()
            .map_err(|_| StoreError::LockPoisoned)?;
        if let Ok(mut existing) = self.read_control_handoff_file_strict_with_store(&primary_path) {
            Self::merge_handoff_record(&mut existing, rec.clone());
            if Self::write_control_handoff_records_unlocked(&primary_path, &existing).is_ok() {
                return Ok(());
            }
        }
        // Primary handoff path is unreadable/truncated/corrupt/unwritable: NEVER overwrite or
        // unlink it. Deduplicate against or atomically update an existing healthy `.spill-*.jsonl`
        // file if present; otherwise atomically create a fresh isolated `0600` self-sealed spill.
        if let Ok(files) = Self::list_control_handoff_files_unlocked(db_path) {
            let mut last_writable_spill: Option<(
                std::path::PathBuf,
                Vec<DurableControlSettlementRecord>,
            )> = None;
            for path in files {
                if path == primary_path {
                    continue;
                }
                if let Ok(existing) = self.read_control_handoff_file_strict_with_store(&path) {
                    if existing.iter().any(|e| {
                        e.agent_id == rec.agent_id
                            && e.shim_generation_id == rec.shim_generation_id
                            && e.shim_instance_id == rec.shim_instance_id
                            && e.op_id == rec.op_id
                            && e.sub_index == rec.sub_index
                            && e.rpc_key == rec.rpc_key
                            && e.status == rec.status
                    }) {
                        return Ok(());
                    }
                    last_writable_spill = Some((path, existing));
                }
            }
            if let Some((spill, mut existing)) = last_writable_spill {
                Self::merge_handoff_record(&mut existing, rec.clone());
                if Self::write_control_handoff_records_unlocked(&spill, &existing).is_ok() {
                    return Ok(());
                }
            }
        }
        let spill_path = Self::control_settlement_spill_path(db_path);
        Self::write_control_handoff_records_unlocked(&spill_path, std::slice::from_ref(rec))?;
        Ok(())
    }

    /// Inspects ALL uncollected `R39-04` / `R40-05` handoff files (primary + overflow spills)
    /// fail-closed: distinguishes `NotFound` from permission/I/O/corruption errors (`had_io_error`).
    pub fn inspect_control_settlement_handoff(
        &self,
        agent_id: Option<&str>,
    ) -> ControlHandoffInspection {
        let Some(db_path) = self.db_path.as_deref() else {
            return ControlHandoffInspection::default();
        };
        let Ok(_guard) = self.control_handoff_io_lock.lock() else {
            return ControlHandoffInspection {
                records: Vec::new(),
                had_io_error: true,
            };
        };
        let files = match Self::list_control_handoff_files_unlocked(db_path) {
            Ok(f) => f,
            Err(_) => {
                return ControlHandoffInspection {
                    records: Vec::new(),
                    had_io_error: true,
                };
            }
        };
        let mut out = ControlHandoffInspection::default();
        for file in files {
            match self.read_control_handoff_file_strict_with_store(&file) {
                Ok(recs) => {
                    for rec in recs {
                        if agent_id.is_none_or(|aid| rec.agent_id == aid) {
                            Self::merge_handoff_record(&mut out.records, rec);
                        }
                    }
                }
                Err(_) => {
                    out.had_io_error = true;
                }
            }
        }
        out
    }

    /// Lists all currently readable uncollected `R39-04` durable control settlement handoff
    /// records (optionally filtered by `agent_id`). Prefer [`Self::inspect_control_settlement_handoff`]
    /// whenever callers need fail-closed `had_io_error` detection (`R40-05`).
    pub fn list_control_settlement_handoff(
        &self,
        agent_id: Option<&str>,
    ) -> Vec<DurableControlSettlementRecord> {
        self.inspect_control_settlement_handoff(agent_id).records
    }

    /// Per-file fail-closed idempotent replay of ALL `R39-04` / `R40-05` handoff files (primary +
    /// overflow spills). Never touches or deletes an unreadable/malformed file (sets
    /// `report.had_io_error = true` and continues replaying other readable files); reclaims a file
    /// strictly after all of its records have committed cleanly to SQLite.
    pub fn replay_control_settlement_handoff_report(
        &self,
        agent_id: Option<&str>,
    ) -> Result<ControlHandoffReplayReport, StoreError> {
        let Some(db_path) = self.db_path.as_deref() else {
            return Ok(ControlHandoffReplayReport::default());
        };
        let _guard = self
            .control_handoff_io_lock
            .lock()
            .map_err(|_| StoreError::LockPoisoned)?;
        let files = match Self::list_control_handoff_files_unlocked(db_path) {
            Ok(f) => f,
            Err(_) => {
                return Ok(ControlHandoffReplayReport {
                    had_io_error: true,
                    ..ControlHandoffReplayReport::default()
                });
            }
        };
        let mut report = ControlHandoffReplayReport::default();
        for file in files {
            let raw_records = match self.read_control_handoff_file_strict_with_store(&file) {
                Ok(r) => r,
                Err(_) => {
                    report.had_io_error = true;
                    continue;
                }
            };
            if raw_records.is_empty() {
                continue;
            }
            let mut deduped = Vec::with_capacity(raw_records.len());
            for rec in raw_records {
                Self::merge_handoff_record(&mut deduped, rec);
            }
            let mut remaining = Vec::with_capacity(deduped.len());
            let mut changed_file = false;
            for rec in deduped {
                if let Some(aid) = agent_id
                    && rec.agent_id != aid
                {
                    remaining.push(rec);
                    continue;
                }
                match self.settle_shim_control_op_item_verified(
                    &rec.op_id,
                    rec.sub_index,
                    &rec.agent_id,
                    &rec.shim_generation_id,
                    &rec.shim_instance_id,
                    &rec.rpc_key,
                    &rec.status,
                    &rec.error_message,
                    rec.frame_seq,
                ) {
                    Ok(Some(outcome)) => {
                        report.settled_count += 1;
                        changed_file = true;
                        if outcome.applied_to_agent
                            && !report.updated_agents.contains(&rec.agent_id)
                        {
                            report.updated_agents.push(rec.agent_id.clone());
                        }
                    }
                    Ok(None) => {
                        report.had_io_error = true;
                        remaining.push(rec);
                    }
                    Err(_) => {
                        remaining.push(rec);
                    }
                }
            }
            if changed_file
                && Self::write_control_handoff_records_unlocked(&file, &remaining).is_err()
            {
                report.had_io_error = true;
            }
        }
        Ok(report)
    }

    /// Idempotently replays all readable `R39-04` / `R40-05` control settlement handoff files and
    /// returns `(settled_count, updated_agent_ids)`.
    pub fn replay_control_settlement_handoff(
        &self,
        agent_id: Option<&str>,
    ) -> Result<(usize, Vec<String>), StoreError> {
        let report = self.replay_control_settlement_handoff_report(agent_id)?;
        Ok((report.settled_count, report.updated_agents))
    }

    /// Returns `true` if at least one control operation for `(agent_id, shim_generation_id,
    /// target_field)` has already settled as `'applied'`, so an asynchronously-queued boot or
    /// replayed `SessionInitialized` event can never regress an explicitly applied field.
    pub fn has_applied_shim_control_op_for_field(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        target_field: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let count: i64 = conn.query_row(
            "SELECT COUNT(*)
             FROM shim_control_operations
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND target_field = ?3
               AND status = 'applied'",
            params![agent_id, shim_generation_id, target_field],
            |r| r.get(0),
        )?;
        Ok(count > 0)
    }

    /// Queries all persisted sub-items for a control operation `op_id` (`R37-02` / `R38-03`),
    /// ordered by `sub_index ASC`. Works across caller timeouts, retries, and daemon cold
    /// reattaches.
    pub fn get_shim_control_operation_by_op_id(
        &self,
        op_id: &str,
    ) -> Result<Vec<StoredShimControlOperationItem>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                    rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                    status, error_message, resolved_at_shim_seq
             FROM shim_control_operations
             WHERE op_id = ?1
             ORDER BY sub_index ASC",
        )?;
        let rows = stmt.query_map(params![op_id], Self::read_control_op_row)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    /// Lists all still-pending (`status IN ('reserved', 'dispatched')`) control operation items
    /// scoped to `(agent_id, shim_generation_id, shim_instance_id)` for cold-reattach hydration
    /// (`R37-02` / `R38-03`).
    pub fn list_pending_shim_control_operations(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Vec<StoredShimControlOperationItem> {
        let Ok(conn) = self.conn.lock() else {
            return Vec::new();
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                    rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                    status, error_message, resolved_at_shim_seq
             FROM shim_control_operations
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3
               AND status IN ('reserved', 'dispatched')
             ORDER BY rpc_id_num ASC, sub_index ASC",
        ) else {
            return Vec::new();
        };
        let Ok(rows) = stmt.query_map(
            params![agent_id, shim_generation_id, shim_instance_id],
            Self::read_control_op_row,
        ) else {
            return Vec::new();
        };
        rows.flatten().collect()
    }

    /// Lists all still-pending (`status IN ('reserved', 'dispatched')`) control operation items
    /// across ALL shim generations/instances of `agent_id` for dead-instance startup convergence
    /// (`R39-03` / `R39-04`).
    pub fn list_all_pending_shim_control_operations_for_agent(
        &self,
        agent_id: &str,
    ) -> Vec<StoredShimControlOperationItem> {
        let Ok(conn) = self.conn.lock() else {
            return Vec::new();
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                    rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                    status, error_message, resolved_at_shim_seq
             FROM shim_control_operations
             WHERE agent_id = ?1
               AND status IN ('reserved', 'dispatched')
             ORDER BY rpc_id_num ASC, sub_index ASC",
        ) else {
            return Vec::new();
        };
        let Ok(rows) = stmt.query_map(params![agent_id], Self::read_control_op_row) else {
            return Vec::new();
        };
        rows.flatten().collect()
    }

    /// Persists an outbound JSON-RPC binding (`kind = "prompt"` or `"control"`) scoped strictly
    /// by `(agent_id, shim_generation_id, shim_instance_id, rpc_key)` BEFORE writing the request
    /// to shim stdin (`R34-01` / `R35-01`). Also advances `shim_rpc_id_watermarks` atomically.
    pub fn upsert_shim_rpc_binding(&self, rec: &StoredShimRpcBinding) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO shim_rpc_bindings (
                agent_id, shim_generation_id, shim_instance_id, rpc_key, rpc_id_num,
                kind, turn_id, method, resolved_at_shim_seq, created_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
             ON CONFLICT(agent_id, shim_generation_id, shim_instance_id, rpc_key) DO UPDATE SET
                rpc_id_num = excluded.rpc_id_num,
                kind = excluded.kind,
                turn_id = CASE WHEN excluded.turn_id != '' THEN excluded.turn_id ELSE shim_rpc_bindings.turn_id END,
                method = CASE WHEN excluded.method != '' THEN excluded.method ELSE shim_rpc_bindings.method END,
                resolved_at_shim_seq = MAX(shim_rpc_bindings.resolved_at_shim_seq, excluded.resolved_at_shim_seq)",
            params![
                rec.agent_id,
                rec.shim_generation_id,
                rec.shim_instance_id,
                rec.rpc_key,
                rec.rpc_id_num,
                rec.kind,
                rec.turn_id,
                rec.method,
                rec.resolved_at_shim_seq as i64,
                now_str,
            ],
        )?;
        if rec.rpc_id_num > 0 {
            let next_wm = rec.rpc_id_num.saturating_add(1);
            tx.execute(
                "INSERT INTO shim_rpc_id_watermarks (
                    agent_id, shim_generation_id, shim_instance_id, next_rpc_id, updated_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(agent_id, shim_generation_id, shim_instance_id) DO UPDATE SET
                    next_rpc_id = MAX(shim_rpc_id_watermarks.next_rpc_id, excluded.next_rpc_id),
                    updated_at = excluded.updated_at",
                params![
                    rec.agent_id,
                    rec.shim_generation_id,
                    rec.shim_instance_id,
                    next_wm,
                    now_str,
                ],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Removes a JSON-RPC binding strictly after a confirmed pre-send write failure (never on
    /// `WriteAckTimedOut` / uncertain delivery, `R34-01`).
    pub fn delete_shim_rpc_binding(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM shim_rpc_bindings
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3
               AND rpc_key = ?4",
            params![agent_id, shim_generation_id, shim_instance_id, rpc_key],
        )?;
        Ok(())
    }

    /// Marks a persisted JSON-RPC binding as observed-resolved at `resolved_at_shim_seq` without
    /// deleting it yet; actual deletion waits until `confirmed_shim_cursor >= resolved_at_shim_seq`
    /// with zero unrecovered gaps (`R34-01`).
    pub fn mark_shim_rpc_binding_resolved(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<(), StoreError> {
        if resolved_at_shim_seq == 0 {
            return Ok(());
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE shim_rpc_bindings
             SET resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?5)
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3
               AND rpc_key = ?4",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                rpc_key,
                resolved_at_shim_seq as i64,
            ],
        )?;
        Ok(())
    }

    /// Lists all persisted JSON-RPC bindings scoped strictly to `(agent_id, shim_generation_id,
    /// shim_instance_id)` for cold-reattach hydration and legacy-gap suffix attribution (`R34-01`).
    pub fn list_shim_rpc_bindings(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Vec<StoredShimRpcBinding> {
        let Ok(conn) = self.conn.lock() else {
            return Vec::new();
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT rpc_key, rpc_id_num, kind, turn_id, method, resolved_at_shim_seq
             FROM shim_rpc_bindings
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3
             ORDER BY rowid ASC",
        ) else {
            return Vec::new();
        };
        stmt.query_map(
            params![agent_id, shim_generation_id, shim_instance_id],
            |r| {
                Ok(StoredShimRpcBinding {
                    agent_id: agent_id.to_string(),
                    shim_generation_id: shim_generation_id.to_string(),
                    shim_instance_id: shim_instance_id.to_string(),
                    rpc_key: r.get(0)?,
                    rpc_id_num: r.get(1)?,
                    kind: r.get(2)?,
                    turn_id: r.get(3)?,
                    method: r.get(4)?,
                    resolved_at_shim_seq: r.get::<_, i64>(5)?.max(0) as u64,
                })
            },
        )
        .ok()
        .map(|rows| rows.flatten().collect())
        .unwrap_or_default()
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
        let tx = conn.transaction()?;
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

    /// Returns `true` if `agent_id` still has any unverified (`state NOT IN ('delivered', 'sent')`)
    /// row in `pending_prompt_dispatches` (R15-03).
    pub fn has_unverified_pending_prompt_dispatch(
        &self,
        agent_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let exists: bool = conn.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM pending_prompt_dispatches
                WHERE agent_id = ?1 AND state NOT IN ('delivered', 'sent')
             )",
            params![agent_id],
            |r| r.get(0),
        )?;
        Ok(exists)
    }

    /// Returns ALL delivered-but-unfinalized prompt dispatch rows for `agent_id`
    /// (`state IN ('delivered', 'sent')`) ordered oldest-first so cold shim reattach can
    /// rehydrate EVERY pending spill buffer without overwriting a newer live turn (R15-03).
    pub fn list_delivered_pending_prompt_dispatches(
        &self,
        agent_id: &str,
    ) -> Result<Vec<StoredPendingPromptDispatch>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                    shim_generation_id, shim_instance_id, prepared_at_shim_seq
             FROM pending_prompt_dispatches
             WHERE agent_id = ?1 AND state IN ('delivered', 'sent')
             ORDER BY created_at ASC, rowid ASC",
        )?;
        let rows = stmt.query_map(params![agent_id], |r| {
            let badges_json: String = r.get(4)?;
            let badges: Vec<PromptBadge> = serde_json::from_str(&badges_json).unwrap_or_default();
            Ok(StoredPendingPromptDispatch {
                agent_id: agent_id.to_string(),
                message_id: r.get(0)?,
                queue_id: r.get(1)?,
                turn_id: r.get(2)?,
                visible_text: r.get(3)?,
                badges,
                tree_oid: r.get(5)?,
                state: r.get(6)?,
                shim_generation_id: r.get(7)?,
                shim_instance_id: r.get(8)?,
                prepared_at_shim_seq: r.get::<_, i64>(9)?.max(0) as u64,
                already_existed: true,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    /// Returns the newest delivered-but-unfinalized prompt dispatch row for `agent_id`
    /// (`state IN ('delivered', 'sent')`), used to rehydrate active-turn routing & spill buffers
    /// on cold shim reattach before replayed frames are ingested (R14-02).
    pub fn get_latest_delivered_pending_prompt_dispatch(
        &self,
        agent_id: &str,
    ) -> Result<Option<StoredPendingPromptDispatch>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let row = conn
            .query_row(
                "SELECT message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                        shim_generation_id, shim_instance_id, prepared_at_shim_seq
                 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND state IN ('delivered', 'sent')
                 ORDER BY created_at DESC, rowid DESC
                 LIMIT 1",
                params![agent_id],
                |r| {
                    let badges_json: String = r.get(4)?;
                    let badges: Vec<PromptBadge> =
                        serde_json::from_str(&badges_json).unwrap_or_default();
                    Ok(StoredPendingPromptDispatch {
                        agent_id: agent_id.to_string(),
                        message_id: r.get(0)?,
                        queue_id: r.get(1)?,
                        turn_id: r.get(2)?,
                        visible_text: r.get(3)?,
                        badges,
                        tree_oid: r.get(5)?,
                        state: r.get(6)?,
                        shim_generation_id: r.get(7)?,
                        shim_instance_id: r.get(8)?,
                        prepared_at_shim_seq: r.get::<_, i64>(9)?.max(0) as u64,
                        already_existed: true,
                    })
                },
            )
            .optional()?;
        Ok(row)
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
                TimelinePayload::StatusChanged {
                    status: AgentStatus::Idle | AgentStatus::Closed | AgentStatus::Error { .. },
                } => {
                    saw_settled_status = true;
                }
                TimelinePayload::AssistantMessage {
                    streaming: true, ..
                } => {
                    if let Some(ref tid) = ev.turn_id
                        && !tid.is_empty()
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
        let Ok(conn) = self.conn.lock() else {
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
        let mut out = std::collections::HashSet::new();
        let Ok(conn) = self.conn.lock() else {
            return out;
        };
        let live_busy_turn_id: Option<String> = conn
            .query_row(
                "SELECT status_json FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get::<_, String>(0),
            )
            .ok()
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
        if let Ok(mut stmt) =
            conn.prepare("SELECT turn_id FROM pending_prompt_dispatches WHERE agent_id = ?1")
            && let Ok(rows) = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
        {
            for tid in rows.flatten() {
                if !tid.trim().is_empty() {
                    unfinalized_turns.insert(tid);
                }
            }
        }
        let Ok(mut stmt) = conn.prepare(
            "SELECT turn_id, event_type, payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type IN ('assistant_message', 'status_changed', 'tool_call')
             ORDER BY seq ASC",
        ) else {
            return out;
        };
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
        let mut current_turn: Option<String> = None;

        if let Ok(rows) = stmt.query_map(params![agent_id], |r| {
            Ok((
                r.get::<_, Option<String>>(0)?,
                r.get::<_, Option<String>>(1)?,
                r.get::<_, String>(2)?,
            ))
        }) {
            for (turn_id_opt, event_type_opt, payload_json) in rows.flatten() {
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
                        if let Some(tid) = tid
                            && let Ok(TimelinePayload::ToolCall {
                                call_id, status, ..
                            }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                        {
                            if seen_turn_set.insert(tid.clone()) {
                                seen_turns.push(tid.clone());
                            }
                            current_turn = Some(tid.clone());
                            if status == ToolCallStatus::Running {
                                open_tools_by_turn.entry(tid).or_default().insert(call_id);
                            } else if let Some(set) = open_tools_by_turn.get_mut(&tid) {
                                set.remove(&call_id);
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
        for tid in seen_turns {
            if live_busy_turn_id.as_deref() == Some(tid.as_str()) {
                continue;
            }
            if unfinalized_turns.contains(&tid) {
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
            if ended_by_status.contains(&tid)
                || (has_finalized_assistant.contains(&tid) && live_busy_turn_id.is_none())
            {
                out.insert(tid);
            }
        }
        out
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
        let Ok(conn) = self.conn.lock() else {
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
        let Ok(conn) = self.conn.lock() else {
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
        let Ok(conn) = self.conn.lock() else {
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
        let Ok(conn) = self.conn.lock() else {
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
        let tx = conn.transaction()?;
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
        let Ok(conn) = self.conn.lock() else {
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
        let Ok(conn) = self.conn.lock() else {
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
        let Ok(conn) = self.conn.lock() else {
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

    /// Fetch the most recent `limit` timeline events for an agent in chronological (`seq ASC`) order.
    pub fn fetch_recent_timeline(
        &self,
        agent_id: &str,
        limit: usize,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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

    pub fn delete_agent(&self, agent_id: &str) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        search::delete_daemon_fts_for_agent(&tx, agent_id)?;
        tx.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM pending_prompt_dispatches WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM pending_turn_replay_checkpoints WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM pending_turn_replay_tail WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM driver_deferred_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM unrecovered_turn_frame_gaps WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM shim_rpc_bindings WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM shim_rpc_id_watermarks WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM shim_control_operations WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM side_question_threads WHERE parent_agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute("DELETE FROM agents WHERE agent_id = ?1", params![agent_id])?;
        tx.commit()?;
        Ok(())
    }

    pub fn list_agents(&self, workspace_id: Option<&str>) -> Result<Vec<AgentSummary>, StoreError> {
        self.list_agents_filtered(workspace_id, false, false, None)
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
        let shim_src = (source_shim_seq > 0).then_some((source_shim_seq, source_shim_gen));
        let (ev_opt, mutated) = self.append_timeline_event_deduped_inner(
            agent_id, epoch, turn_id, payload, None, shim_src,
        )?;
        let ev = ev_opt.ok_or_else(|| {
            StoreError::InvalidArgument("uncheckpointed timeline append returned None".into())
        })?;
        Ok((ev, mutated))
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
        let (ev_opt, mutated) = self.append_timeline_event_deduped_inner(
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
        let tx = conn.transaction()?;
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

    fn append_timeline_event_deduped_inner(
        &self,
        agent_id: &str,
        epoch: u32,
        turn_id: Option<&str>,
        payload: TimelinePayload,
        replay_cp: Option<(&str, &str, u64, u64)>,
        shim_source: Option<(u64, &str)>,
    ) -> Result<(Option<TimelineEvent>, bool), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        if let Some((cp_msg_id, _, spill_index, _)) = replay_cp
            && Self::replay_checkpoint_already_committed_in_tx(
                &tx,
                agent_id,
                cp_msg_id,
                spill_index,
            )?
        {
            tx.commit()?;
            return Ok((None, false));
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
        tx.commit()?;
        Ok((Some(ev), mutated))
    }

    fn append_timeline_event_in_tx(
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

    fn append_timeline_event_in_tx_with_shim_source(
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
            let has_gap: bool = tx
                .query_row(
                    "SELECT 1 FROM unrecovered_turn_frame_gaps
                     WHERE agent_id = ?1 AND turn_id = ?2
                     LIMIT 1",
                    params![agent_id, tid],
                    |_| Ok(true),
                )
                .optional()?
                .unwrap_or(false);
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
            let latest_row: Option<(i64, Option<String>, String, String)> = tx
                .query_row(
                    "SELECT seq, coalesce_key, payload_json, timestamp
                     FROM timeline_events
                     WHERE agent_id = ?1
                     ORDER BY seq DESC
                     LIMIT 1",
                    params![agent_id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .optional()?;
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
                     WHERE agent_id = ?1 AND event_type = 'permission_request'
                     ORDER BY seq DESC",
                )?;
                let mut found = None;
                let rows = stmt.query_map(params![agent_id], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)? as u32,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                })?;
                for row in rows.flatten() {
                    if let Ok(TimelinePayload::PermissionRequest {
                        request_id: ref existing_req_id,
                        ..
                    }) = serde_json::from_str::<TimelinePayload>(&row.4)
                        && existing_req_id == incoming_req_id
                    {
                        found = Some(row);
                        break;
                    }
                }
                found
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
                     WHERE agent_id = ?1 AND event_type = 'permission_resolved'
                     ORDER BY seq DESC",
                )?;
                let mut found = None;
                let rows = stmt.query_map(params![agent_id], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)? as u32,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                })?;
                for row in rows.flatten() {
                    if let Ok(TimelinePayload::PermissionResolved {
                        request_id: ref existing_req_id,
                        ..
                    }) = serde_json::from_str::<TimelinePayload>(&row.4)
                        && existing_req_id == incoming_req_id
                    {
                        found = Some(row);
                        break;
                    }
                }
                found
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
        if ckey.is_none()
            && effective_shim_seq > 0
            && !effective_shim_gen.is_empty()
            && let Some((ex_seq, ex_epoch, ex_tid, ex_ts)) = tx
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
            let boundary_seq = query_coalesce_boundary_seq(tx, true, agent_id, &payload, None);
            let superseded_rows: Vec<SupersededTimelineRow> = {
                if let Ok(mut sel_stmt) = tx.prepare_cached(
                    "SELECT seq, epoch, turn_id, timestamp, payload_json, source_shim_seq, source_shim_gen,
                            CASE WHEN first_source_shim_seq > 0 THEN first_source_shim_seq ELSE source_shim_seq END
                     FROM timeline_events
                     WHERE agent_id = ?1 AND seq > ?2 AND coalesce_key = ?3
                     ORDER BY seq ASC",
                ) {
                    sel_stmt
                        .query_map(params![agent_id, boundary_seq, key_val], |r| {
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
                        })
                        .ok()
                        .map(|rows| rows.flatten().collect())
                        .unwrap_or_default()
                } else {
                    Vec::new()
                }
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
                let existing_pre_boundary: Option<(i64, u32, Option<String>, String, String, u64)> =
                    tx.query_row(
                        "SELECT seq, epoch, turn_id, timestamp, payload_json, source_shim_seq
                         FROM timeline_events
                         WHERE agent_id = ?1 AND seq <= ?2 AND coalesce_key = ?3 AND event_type = ?4
                         ORDER BY seq DESC
                         LIMIT 1",
                        params![agent_id, boundary_seq, key_val, event_type],
                        |r| {
                            Ok((
                                r.get::<_, i64>(0)?,
                                r.get::<_, i64>(1)? as u32,
                                r.get::<_, Option<String>>(2)?,
                                r.get::<_, String>(3)?,
                                r.get::<_, String>(4)?,
                                r.get::<_, i64>(5)?.max(0) as u64,
                            ))
                        },
                    )
                    .optional()?;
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
                        search::delete_daemon_fts_by_seqs(tx, &[existing_seq])?;
                        search::sync_daemon_fts_upsert(tx, existing_seq, agent_id, &payload)?;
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
                search::delete_daemon_fts_by_seqs(tx, &[ex_seq])?;
                search::sync_daemon_fts_upsert(tx, ex_seq, agent_id, &payload)?;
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
            search::delete_daemon_fts_by_seqs(tx, &superseded_seqs)?;
            if let Ok(mut del_stmt) = tx.prepare_cached(
                "DELETE FROM timeline_events WHERE agent_id = ?1 AND seq > ?2 AND coalesce_key = ?3",
            ) {
                let _ = del_stmt.execute(params![agent_id, boundary_seq, key_val]);
            }
        }

        patch_agent_message_delivery_in_table(tx, true, agent_id, &payload)?;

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
        search::sync_daemon_fts_upsert(tx, seq as i64, agent_id, &payload)?;

        if let TimelinePayload::StatusChanged { ref status } = payload {
            let status_json = serde_json::to_string(status)?;
            let mut upd_stmt = tx.prepare_cached(
                "UPDATE agents SET latest_seq = ?1, status_json = ?2, updated_at = ?3 WHERE agent_id = ?4",
            )?;
            upd_stmt.execute(params![seq as i64, status_json, now_str, agent_id])?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        Ok(
            find_user_prompt_by_message_id_conn(&conn, agent_id, message_id)?
                .map(|(turn_id, _, _, _)| turn_id),
        )
    }

    /// Persisted two-phase prompt dispatch intent stored in `pending_prompt_dispatches`
    /// (`state` = `'dispatched'` written ahead of Phase B `permit.send` and committed before
    /// sending, so post-send SQLite write failures + orchestrator restart never re-send)
    /// (R6-01 / R6-02 / R7-03).
    pub fn get_pending_prompt_dispatch(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<Option<StoredPendingPromptDispatch>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let row = conn
            .query_row(
                "SELECT queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                        shim_generation_id, shim_instance_id, prepared_at_shim_seq
                 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND message_id = ?2",
                params![agent_id, message_id],
                |r| {
                    Ok((
                        r.get::<_, Option<String>>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, Option<String>>(4)?,
                        r.get::<_, String>(5)?,
                        r.get::<_, String>(6)?,
                        r.get::<_, String>(7)?,
                        r.get::<_, i64>(8)?,
                    ))
                },
            )
            .optional()?;
        Ok(row.map(
            |(
                queue_id,
                turn_id,
                visible_text,
                badges_json,
                tree_oid,
                state,
                shim_generation_id,
                shim_instance_id,
                prepared_at_shim_seq,
            )| {
                let badges: Vec<PromptBadge> =
                    serde_json::from_str(&badges_json).unwrap_or_default();
                StoredPendingPromptDispatch {
                    agent_id: agent_id.to_string(),
                    message_id: message_id.to_string(),
                    queue_id,
                    turn_id,
                    visible_text,
                    badges,
                    tree_oid,
                    state,
                    shim_generation_id,
                    shim_instance_id,
                    prepared_at_shim_seq: prepared_at_shim_seq.max(0) as u64,
                    already_existed: true,
                }
            },
        ))
    }

    /// Looks up any unfinalized `pending_prompt_dispatches` row associated with `(agent_id, queue_id)`
    /// (matching either the explicit `queue_id` column or the canonical `u_q_<queue_id>` message ID)
    /// so `remove_queued_user_prompt` never orphans an already-dispatched intent (R7-02).
    pub fn get_pending_prompt_dispatch_by_queue_id(
        &self,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<Option<StoredPendingPromptDispatch>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let stable_msg_id = format!("u_q_{queue_id}");
        let row = conn
            .query_row(
                "SELECT message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                        shim_generation_id, shim_instance_id, prepared_at_shim_seq
                 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND (queue_id = ?2 OR message_id = ?3)
                 LIMIT 1",
                params![agent_id, queue_id, stable_msg_id],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, Option<String>>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                        r.get::<_, Option<String>>(5)?,
                        r.get::<_, String>(6)?,
                        r.get::<_, String>(7)?,
                        r.get::<_, String>(8)?,
                        r.get::<_, i64>(9)?,
                    ))
                },
            )
            .optional()?;
        Ok(row.map(
            |(
                message_id,
                qid,
                turn_id,
                visible_text,
                badges_json,
                tree_oid,
                state,
                shim_generation_id,
                shim_instance_id,
                prepared_at_shim_seq,
            )| {
                let badges: Vec<PromptBadge> =
                    serde_json::from_str(&badges_json).unwrap_or_default();
                StoredPendingPromptDispatch {
                    agent_id: agent_id.to_string(),
                    message_id,
                    queue_id: qid,
                    turn_id,
                    visible_text,
                    badges,
                    tree_oid,
                    state,
                    shim_generation_id,
                    shim_instance_id,
                    prepared_at_shim_seq: prepared_at_shim_seq.max(0) as u64,
                    already_existed: true,
                }
            },
        ))
    }

    /// Phase A of two-phase recoverable prompt dispatch (R5-03 / R5-07 / R6-01 / R6-02 / R8-01 / N8-01):
    /// atomically persists a pre-send `'prepared'` intent in `pending_prompt_dispatches`
    /// BEFORE Phase B `permit.send` without touching visible `timeline_events` or FTS5.
    ///
    /// - Fresh insert commits `state = 'prepared'` and returns `already_existed = false`.
    /// - After Phase B `permit.send` succeeds, the caller promotes the row to `'delivered'` via
    ///   `mark_pending_prompt_dispatch_delivered` so post-restart recovery has explicit receipt
    ///   evidence.
    /// - If `(agent_id, message_id)` ALREADY exists, returns the ORIGINAL `(turn_id, payload, state)`
    ///   with `already_existed = true` untouched so recovery can distinguish verified `'delivered'`
    ///   (finalize Phase C without re-sending), in-process `failed_before_send` (retry send once),
    ///   and uncertain post-restart `'prepared'` / legacy `'pending'` / `'dispatched'` (preserve
    ///   queue item and return a recoverable error without fabricating `UserPrompt`).
    pub fn record_pending_prompt_dispatch(
        &self,
        req: &ProtectiveQueueCommitRequest<'_>,
        queue_id: Option<&str>,
    ) -> Result<StoredPendingPromptDispatch, StoreError> {
        self.record_pending_prompt_dispatch_with_shim_context(req, queue_id, "", 0)
    }

    /// Variant of [`Self::record_pending_prompt_dispatch`] that also persists the active shim
    /// generation token and current shim cursor sequence for safe live-shim retry reconciliation
    /// (R17-02 / R17-03).
    pub fn record_pending_prompt_dispatch_with_shim_context(
        &self,
        req: &ProtectiveQueueCommitRequest<'_>,
        queue_id: Option<&str>,
        shim_generation_id: &str,
        prepared_at_shim_seq: u64,
    ) -> Result<StoredPendingPromptDispatch, StoreError> {
        self.record_pending_prompt_dispatch_with_shim_identity(
            req,
            queue_id,
            shim_generation_id,
            "",
            prepared_at_shim_seq,
        )
    }

    /// Variant of [`Self::record_pending_prompt_dispatch_with_shim_context`] that also persists the
    /// physical `shim_instance_id` of the active shim process so a newly spawned shim process can
    /// NEVER use its empty ledger to cancel this intent (R27-03).
    pub fn record_pending_prompt_dispatch_with_shim_identity(
        &self,
        req: &ProtectiveQueueCommitRequest<'_>,
        queue_id: Option<&str>,
        shim_generation_id: &str,
        shim_instance_id: &str,
        prepared_at_shim_seq: u64,
    ) -> Result<StoredPendingPromptDispatch, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let existing = tx
            .query_row(
                "SELECT queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                        shim_generation_id, shim_instance_id, prepared_at_shim_seq
                 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND message_id = ?2",
                params![req.agent_id, req.message_id],
                |r| {
                    Ok((
                        r.get::<_, Option<String>>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, Option<String>>(4)?,
                        r.get::<_, String>(5)?,
                        r.get::<_, String>(6)?,
                        r.get::<_, String>(7)?,
                        r.get::<_, i64>(8)?,
                    ))
                },
            )
            .optional()?;
        if let Some((
            ex_qid,
            ex_tid,
            ex_text,
            ex_badges_json,
            ex_tree,
            ex_state,
            ex_sgen,
            ex_sinst,
            ex_pseq,
        )) = existing
        {
            tx.commit()?;
            let badges: Vec<PromptBadge> =
                serde_json::from_str(&ex_badges_json).unwrap_or_default();
            return Ok(StoredPendingPromptDispatch {
                agent_id: req.agent_id.to_string(),
                message_id: req.message_id.to_string(),
                queue_id: ex_qid,
                turn_id: ex_tid,
                visible_text: ex_text,
                badges,
                tree_oid: ex_tree,
                state: ex_state,
                shim_generation_id: ex_sgen,
                shim_instance_id: ex_sinst,
                prepared_at_shim_seq: ex_pseq.max(0) as u64,
                already_existed: true,
            });
        }
        let badges_json = serde_json::to_string(&req.badges)?;
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO pending_prompt_dispatches
             (agent_id, message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state, created_at, shim_generation_id, shim_instance_id, prepared_at_shim_seq)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 'prepared', ?8, ?9, ?10, ?11)",
            params![
                req.agent_id,
                req.message_id,
                queue_id,
                req.turn_id,
                req.visible_text,
                badges_json,
                req.tree_oid,
                now_str,
                shim_generation_id,
                shim_instance_id,
                prepared_at_shim_seq as i64,
            ],
        )?;
        tx.commit()?;
        Ok(StoredPendingPromptDispatch {
            agent_id: req.agent_id.to_string(),
            message_id: req.message_id.to_string(),
            queue_id: queue_id.map(ToOwned::to_owned),
            turn_id: req.turn_id.to_string(),
            visible_text: req.visible_text.to_string(),
            badges: req.badges.clone(),
            tree_oid: req.tree_oid.map(ToOwned::to_owned),
            state: "prepared".to_string(),
            shim_generation_id: shim_generation_id.to_string(),
            shim_instance_id: shim_instance_id.to_string(),
            prepared_at_shim_seq,
            already_existed: false,
        })
    }

    /// Atomically promotes `pending_prompt_dispatches.state` to `'delivered'` AND persists any
    /// driver-deferred prompt (`driver_deferred_prompts`, preserving any `'activated'` tombstone)
    /// inside ONE SQLite transaction (R16-03). If either statement fails, the ENTIRE transaction
    /// rolls back so `pending_prompt_dispatches` NEVER advances to `'delivered'` without the
    /// matching `driver_deferred_prompts` row.
    pub fn mark_pending_prompt_dispatch_delivered_atomic(
        &self,
        agent_id: &str,
        message_id: &str,
        deferred_driver_prompt: Option<&StoredDriverDeferredPrompt>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        tx.execute(
            "UPDATE pending_prompt_dispatches
             SET state = 'delivered'
             WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
        )?;
        if let Some(deferred) = deferred_driver_prompt {
            Self::upsert_driver_deferred_prompt_in_tx(&tx, deferred)?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Lists all unverified (`state NOT IN ('delivered', 'sent')`) `pending_prompt_dispatches`
    /// rows for `agent_id` in oldest-first order for authoritative surviving-shim reconciliation
    /// on cold reattach (R16-01 / R16-03).
    pub fn list_unverified_pending_prompt_dispatches(
        &self,
        agent_id: &str,
    ) -> Result<Vec<StoredPendingPromptDispatch>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT agent_id, message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                    shim_generation_id, shim_instance_id, prepared_at_shim_seq
             FROM pending_prompt_dispatches
             WHERE agent_id = ?1 AND state NOT IN ('delivered', 'sent')
             ORDER BY rowid ASC",
        )?;
        let rows = stmt.query_map(params![agent_id], |r| {
            let badges_json: String = r.get(5)?;
            let badges: Vec<PromptBadge> = serde_json::from_str(&badges_json).unwrap_or_default();
            Ok(StoredPendingPromptDispatch {
                agent_id: r.get(0)?,
                message_id: r.get(1)?,
                queue_id: r.get(2)?,
                turn_id: r.get(3)?,
                visible_text: r.get(4)?,
                badges,
                tree_oid: r.get(6)?,
                state: r.get(7)?,
                shim_generation_id: r.get(8)?,
                shim_instance_id: r.get(9)?,
                prepared_at_shim_seq: r.get::<_, i64>(10)?.max(0) as u64,
                already_existed: true,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    /// Lists all still-active (`state != 'completed_pending_cleanup'`) turn replay checkpoints
    /// for `agent_id` in oldest-first order for three-source open streaming hydration (R16-04).
    pub fn list_active_turn_replay_checkpoints(
        &self,
        agent_id: &str,
    ) -> Result<Vec<StoredTurnReplayCheckpoint>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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

    /// Durably promotes a `'prepared'` `pending_prompt_dispatches` row to `'delivered'` right
    /// after Phase B `permit.send` succeeds, providing explicit receipt evidence for post-restart
    /// recovery (R6-02 / R8-01).
    pub fn mark_pending_prompt_dispatch_delivered(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE pending_prompt_dispatches
             SET state = 'delivered'
             WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
        )?;
        Ok(())
    }

    /// Legacy alias preserved for callers/tests expecting `mark_pending_prompt_dispatch_sent`.
    pub fn mark_pending_prompt_dispatch_sent(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<(), StoreError> {
        self.mark_pending_prompt_dispatch_delivered(agent_id, message_id)
    }

    /// Promotes any unverified `pending_prompt_dispatches` row matching `(agent_id, turn_id)` to
    /// `'delivered'` once the live driver emits an event referencing `turn_id` (receiver-side
    /// receipt promotion, R8-01).
    pub fn mark_pending_prompt_dispatch_delivered_by_turn(
        &self,
        agent_id: &str,
        turn_id: &str,
    ) -> Result<bool, StoreError> {
        if turn_id.trim().is_empty() {
            return Ok(false);
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let rows = conn.execute(
            "UPDATE pending_prompt_dispatches
             SET state = 'delivered'
             WHERE agent_id = ?1 AND turn_id = ?2 AND state NOT IN ('delivered', 'sent')",
            params![agent_id, turn_id],
        )?;
        Ok(rows > 0)
    }

    /// Atomically removes a queued prompt AND cancels any unverified (`state NOT IN ('delivered',
    /// 'sent')`) `pending_prompt_dispatches` row for `(agent_id, queue_id, message_id)` in one
    /// SQLite transaction. Refuses deletion if a confirmed `'delivered'` / `'sent'` row exists so
    /// a delivered turn can never be orphaned without finalizing `UserPrompt` (R7-02 / R8-01).
    pub fn remove_queued_prompt_and_cancel_unverified_dispatch(
        &self,
        agent_id: &str,
        queue_id: &str,
        message_id: &str,
    ) -> Result<bool, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let confirmed: Option<i64> = tx
            .query_row(
                "SELECT 1 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1
                   AND (queue_id = ?2 OR message_id = ?3)
                   AND state IN ('delivered', 'sent')
                 LIMIT 1",
                params![agent_id, queue_id, message_id],
                |r| r.get(0),
            )
            .optional()?;
        if confirmed.is_some() {
            tx.commit()?;
            return Ok(false);
        }
        tx.execute(
            "DELETE FROM pending_prompt_dispatches
             WHERE agent_id = ?1
               AND (queue_id = ?2 OR message_id = ?3)
               AND state NOT IN ('delivered', 'sent')",
            params![agent_id, queue_id, message_id],
        )?;
        let removed_rows = tx.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
            params![agent_id, queue_id],
        )?;
        tx.commit()?;
        Ok(removed_rows > 0)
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let found: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM timeline_events WHERE agent_id = ?1 AND turn_id = ?2 LIMIT 1",
                params![agent_id, turn_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(found.is_some())
    }

    /// Cancels a pre-send `'prepared'` intent created by the current call when Phase B
    /// deterministically aborted BEFORE sending `DriverCommand::SendPrompt` (e.g. closed driver
    /// channel or swapped driver generation), matched strictly by `(agent_id, message_id, turn_id)`
    /// and refusing to delete any confirmed `'delivered'` / `'sent'` row (R5-07 / R8-01).
    pub fn cancel_unsent_prompt_dispatch(
        &self,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let rows = conn.execute(
            "DELETE FROM pending_prompt_dispatches
             WHERE agent_id = ?1 AND message_id = ?2 AND turn_id = ?3
               AND state NOT IN ('delivered', 'sent')",
            params![agent_id, message_id, turn_id],
        )?;
        Ok(rows > 0)
    }

    /// Removes an unsent `'prepared'` / legacy `'pending'` prompt dispatch intent when delivery
    /// was aborted BEFORE sending to the driver. Never deletes a `'delivered'` / `'sent'` row.
    pub fn delete_pending_prompt_dispatch(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM pending_prompt_dispatches
             WHERE agent_id = ?1 AND message_id = ?2 AND state IN ('prepared', 'pending')",
            params![agent_id, message_id],
        )?;
        Ok(())
    }

    /// Returns true if an unfinalized `'pending'` dispatch intent exists for `(agent_id, message_id)`.
    pub fn has_pending_prompt_dispatch(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let found: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM pending_prompt_dispatches WHERE agent_id = ?1 AND message_id = ?2",
                params![agent_id, message_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(found.is_some())
    }

    /// Execute a raw SQL batch against the underlying SQLite connection. Intended strictly for
    /// cross-crate fault-injection integration tests (e.g., deferred FK commit failures).
    #[doc(hidden)]
    pub fn execute_raw_sql_batch(&self, sql: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute_batch(sql)?;
        Ok(())
    }

    /// Phase C of two-phase recoverable prompt dispatch (R5-03 / R5-07): atomically deletes the
    /// queued prompt (when `delete_queue_item` is true), inserts `UserPrompt` + FTS5 + turn
    /// checkpoint + `agents` cursor updates, and clears `pending_prompt_dispatches` in ONE SQLite
    /// transaction. If `tx.commit()` fails, SQLite rolls back completely with 0 visible timeline
    /// or FTS5 mutations while preserving `pending_prompt_dispatches` for idempotent recovery.
    pub fn finalize_prompt_dispatch_atomic(
        &self,
        req: ProtectiveQueueCommitRequest<'_>,
        delete_queue_item: bool,
    ) -> Result<ProtectiveQueueCommitOutcome, StoreError> {
        let ProtectiveQueueCommitRequest {
            agent_id,
            queue_id,
            turn_id,
            message_id,
            visible_text,
            badges,
            tree_oid,
        } = req;
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;

        let mut duplicate_prompt = false;
        if !message_id.trim().is_empty() {
            let mut dup_stmt = tx.prepare(
                "SELECT payload_json
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND event_type = 'user_prompt'",
            )?;
            let mut rows = dup_stmt.query(params![agent_id])?;
            while let Some(row) = rows.next()? {
                let payload_str: String = row.get(0)?;
                if let Ok(TimelinePayload::UserPrompt {
                    message_id: existing_id,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&payload_str)
                    && existing_id == message_id
                {
                    duplicate_prompt = true;
                    break;
                }
            }
        }

        if delete_queue_item && !queue_id.trim().is_empty() {
            let item_exists: Option<String> = tx
                .query_row(
                    "SELECT queue_id FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
                    params![agent_id, queue_id],
                    |r| r.get(0),
                )
                .optional()?;
            if item_exists.is_none() && !duplicate_prompt {
                tx.execute(
                    "DELETE FROM pending_prompt_dispatches WHERE agent_id = ?1 AND message_id = ?2",
                    params![agent_id, message_id],
                )?;
                tx.commit()?;
                return Ok(ProtectiveQueueCommitOutcome::QueueItemMissing);
            }
            if item_exists.is_some() {
                tx.execute(
                    "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
                    params![agent_id, queue_id],
                )?;
            }
        }

        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let none_attention = serde_json::to_string(&orbit_protocol::AttentionState::None)?
            .trim_matches('"')
            .to_string();

        if duplicate_prompt {
            tx.execute(
                "UPDATE agents
                 SET attention_state = ?1, last_activity_at = ?2, updated_at = ?2
                 WHERE agent_id = ?3",
                params![none_attention, now_str, agent_id],
            )?;
            tx.execute(
                "DELETE FROM pending_prompt_dispatches WHERE agent_id = ?1 AND message_id = ?2",
                params![agent_id, message_id],
            )?;
            tx.commit()?;
            return Ok(ProtectiveQueueCommitOutcome::DuplicatePrompt);
        }

        let payload = TimelinePayload::UserPrompt {
            message_id: message_id.to_string(),
            text: visible_text.to_string(),
            badges,
        };
        let payload_json = serde_json::to_string(&payload)?;
        {
            let mut ins_stmt = tx.prepare_cached(
                "INSERT INTO timeline_events (epoch, agent_id, turn_id, timestamp, payload_json, event_type, coalesce_key)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            )?;
            ins_stmt.execute(params![
                1u32,
                agent_id,
                Some(turn_id),
                now_str,
                payload_json,
                "user_prompt",
                None::<&str>
            ])?;
        }
        let seq = tx.last_insert_rowid() as u64;
        search::sync_daemon_fts_upsert(&tx, seq as i64, agent_id, &payload)?;

        if let Some(oid) = tree_oid {
            let prompt_seq_i64 = i64::try_from(seq)
                .map_err(|_| StoreError::InvalidArgument("prompt_seq exceeds i64".into()))?;
            tx.execute(
                "INSERT INTO turn_checkpoints (agent_id, prompt_seq, turn_id, tree_oid, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(agent_id, prompt_seq) DO UPDATE SET
                    turn_id = excluded.turn_id,
                    tree_oid = excluded.tree_oid,
                    created_at = excluded.created_at",
                params![agent_id, prompt_seq_i64, Some(turn_id), oid, now_str],
            )?;
        }

        tx.execute(
            "UPDATE agents
             SET latest_seq = ?1,
                 read_seq = CASE WHEN read_seq < ?1 THEN ?1 ELSE read_seq END,
                 attention_state = ?2,
                 last_activity_at = ?3,
                 updated_at = ?3
             WHERE agent_id = ?4",
            params![seq as i64, none_attention, now_str, agent_id],
        )?;

        tx.execute(
            "DELETE FROM pending_prompt_dispatches WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
        )?;

        let ev = TimelineEvent {
            seq,
            epoch: 1,
            agent_id: agent_id.to_string(),
            turn_id: Some(turn_id.to_string()),
            timestamp: now,
            payload,
        };
        tx.commit()?;
        Ok(ProtectiveQueueCommitOutcome::Committed(Box::new(ev)))
    }

    /// Reads the durable turn-spill replay checkpoint for `(agent_id, message_id)` (R10-03 / R11-03 / R12-03).
    pub fn get_turn_replay_checkpoint(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<Option<StoredTurnReplayCheckpoint>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let tx = conn.transaction()?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let tx = conn.transaction()?;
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

    /// Phase C1 (R10-03 / R10-04): idempotently commits `UserPrompt` (with exact `turn_id`) +
    /// FTS5 + turn checkpoint + `agents` cursor updates WITHOUT deleting `agent_queued_prompts`,
    /// `pending_prompt_dispatches`, or `pending_turn_replay_checkpoints`. Those rows are cleared
    /// ONLY in Phase C3 (`finalize_prompt_cleanup_atomic`) after strict buffered/spill replay
    /// completes cleanly and exits buffering under `unfinalized_prompts.write()`.
    pub fn finalize_prompt_dispatch_step_c1(
        &self,
        req: ProtectiveQueueCommitRequest<'_>,
    ) -> Result<ProtectiveQueueCommitOutcome, StoreError> {
        let ProtectiveQueueCommitRequest {
            agent_id,
            queue_id: _,
            turn_id,
            message_id,
            visible_text,
            badges,
            tree_oid,
        } = req;
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;

        let mut duplicate_prompt = false;
        if !message_id.trim().is_empty() {
            let mut dup_stmt = tx.prepare(
                "SELECT payload_json
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND event_type = 'user_prompt'",
            )?;
            let mut rows = dup_stmt.query(params![agent_id])?;
            while let Some(row) = rows.next()? {
                let payload_str: String = row.get(0)?;
                if let Ok(TimelinePayload::UserPrompt {
                    message_id: existing_id,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&payload_str)
                    && existing_id == message_id
                {
                    duplicate_prompt = true;
                    break;
                }
            }
        }

        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let none_attention = serde_json::to_string(&orbit_protocol::AttentionState::None)?
            .trim_matches('"')
            .to_string();

        if duplicate_prompt {
            tx.execute(
                "UPDATE agents
                 SET attention_state = ?1, last_activity_at = ?2, updated_at = ?2
                 WHERE agent_id = ?3",
                params![none_attention, now_str, agent_id],
            )?;
            tx.commit()?;
            return Ok(ProtectiveQueueCommitOutcome::DuplicatePrompt);
        }

        let payload = TimelinePayload::UserPrompt {
            message_id: message_id.to_string(),
            text: visible_text.to_string(),
            badges,
        };
        let payload_json = serde_json::to_string(&payload)?;
        {
            let mut ins_stmt = tx.prepare_cached(
                "INSERT INTO timeline_events (epoch, agent_id, turn_id, timestamp, payload_json, event_type, coalesce_key)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            )?;
            ins_stmt.execute(params![
                1u32,
                agent_id,
                Some(turn_id),
                now_str,
                payload_json,
                "user_prompt",
                None::<&str>
            ])?;
        }
        let seq = tx.last_insert_rowid() as u64;
        search::sync_daemon_fts_upsert(&tx, seq as i64, agent_id, &payload)?;

        if let Some(oid) = tree_oid {
            let prompt_seq_i64 = i64::try_from(seq)
                .map_err(|_| StoreError::InvalidArgument("prompt_seq exceeds i64".into()))?;
            tx.execute(
                "INSERT INTO turn_checkpoints (agent_id, prompt_seq, turn_id, tree_oid, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(agent_id, prompt_seq) DO UPDATE SET
                    turn_id = excluded.turn_id,
                    tree_oid = excluded.tree_oid,
                    created_at = excluded.created_at",
                params![agent_id, prompt_seq_i64, Some(turn_id), oid, now_str],
            )?;
        }

        tx.execute(
            "UPDATE agents
             SET latest_seq = ?1,
                 read_seq = CASE WHEN read_seq < ?1 THEN ?1 ELSE read_seq END,
                 attention_state = ?2,
                 last_activity_at = ?3,
                 updated_at = ?3
             WHERE agent_id = ?4",
            params![seq as i64, none_attention, now_str, agent_id],
        )?;

        let ev = TimelineEvent {
            seq,
            epoch: 1,
            agent_id: agent_id.to_string(),
            turn_id: Some(turn_id.to_string()),
            timestamp: now,
            payload,
        };
        tx.commit()?;
        Ok(ProtectiveQueueCommitOutcome::Committed(Box::new(ev)))
    }

    fn upsert_driver_deferred_prompt_in_tx(
        tx: &rusqlite::Transaction<'_>,
        item: &StoredDriverDeferredPrompt,
    ) -> Result<(), StoreError> {
        let already_activated: bool = tx.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM driver_deferred_prompts
                WHERE agent_id = ?1 AND state = 'activated'
                  AND (message_id = ?2 OR turn_id = ?3)
             )",
            params![item.agent_id, item.message_id, item.turn_id],
            |r| r.get(0),
        )?;
        if already_activated {
            return Ok(());
        }
        if item.priority_kind == "interrupt_replacement" {
            tx.execute(
                "DELETE FROM driver_deferred_prompts
                 WHERE agent_id = ?1 AND state = 'queued' AND priority_kind = 'interrupt_replacement'
                   AND message_id != ?2",
                params![item.agent_id, item.message_id],
            )?;
        }
        let existing_seq: Option<i64> = tx
            .query_row(
                "SELECT seq_order FROM driver_deferred_prompts
                 WHERE agent_id = ?1 AND message_id = ?2",
                params![item.agent_id, item.message_id],
                |r| r.get(0),
            )
            .optional()?;
        let seq_order = match existing_seq {
            Some(seq) => seq,
            None => tx.query_row(
                "SELECT COALESCE(MAX(seq_order), 0) + 1 FROM driver_deferred_prompts WHERE agent_id = ?1",
                params![item.agent_id],
                |r| r.get(0),
            )?,
        };
        let msg_ids_json = serde_json::to_string(&item.message_ids)?;
        let created_at = if item.created_at.trim().is_empty() {
            Utc::now().to_rfc3339()
        } else {
            item.created_at.clone()
        };
        tx.execute(
            "INSERT INTO driver_deferred_prompts
                (agent_id, message_id, turn_id, priority_kind, prompt_text, origin_json,
                 behavior_json, message_ids_json, state, seq_order, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 'queued', ?9, ?10)
             ON CONFLICT(agent_id, message_id) DO UPDATE SET
                turn_id = excluded.turn_id,
                priority_kind = excluded.priority_kind,
                prompt_text = excluded.prompt_text,
                origin_json = excluded.origin_json,
                behavior_json = excluded.behavior_json,
                message_ids_json = excluded.message_ids_json,
                state = 'queued'",
            params![
                item.agent_id,
                item.message_id,
                item.turn_id,
                item.priority_kind,
                item.prompt_text,
                item.origin_json,
                item.behavior_json,
                msg_ids_json,
                seq_order,
                created_at,
            ],
        )?;
        Ok(())
    }

    /// Persists a driver-deferred prompt (`state = 'queued'`) if `TurnActivated` has not already
    /// marked it `'activated'` (R15-01).
    pub fn upsert_driver_deferred_prompt_if_not_activated(
        &self,
        item: &StoredDriverDeferredPrompt,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        Self::upsert_driver_deferred_prompt_in_tx(&tx, item)?;
        tx.commit()?;
        Ok(())
    }

    /// Durably persists (or updates) an active pending permission gate + its provider RPC routing
    /// metadata so cold daemon restarts and `AliveButBusy` transient windows preserve both the
    /// daemon's pending list and the provider's RPC reply route (R20-03 / R21-03).
    ///
    /// Never resurrects a `request_id` already committed to `resolved_permission_requests`.
    pub fn upsert_pending_permission_request(
        &self,
        rec: &StoredPendingPermissionRequest,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let already_resolved: bool = conn
            .query_row(
                "SELECT EXISTS(
                    SELECT 1 FROM resolved_permission_requests
                    WHERE agent_id = ?1 AND request_id = ?2
                 )",
                params![rec.agent_id, rec.request_id],
                |r| r.get(0),
            )
            .unwrap_or(false);
        if already_resolved {
            return Ok(());
        }
        conn.execute(
            "INSERT INTO pending_permission_requests
                (agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                 provider_rpc_id_json, provider_routing_json, summary_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
             ON CONFLICT(agent_id, request_id) DO UPDATE SET
                shim_generation_id = CASE
                    WHEN excluded.shim_generation_id != '' THEN excluded.shim_generation_id
                    ELSE pending_permission_requests.shim_generation_id
                END,
                source_shim_seq = CASE
                    WHEN excluded.source_shim_seq > 0 THEN excluded.source_shim_seq
                    ELSE pending_permission_requests.source_shim_seq
                END,
                turn_id = COALESCE(excluded.turn_id, pending_permission_requests.turn_id),
                provider_rpc_id_json = CASE
                    WHEN excluded.provider_rpc_id_json != 'null' THEN excluded.provider_rpc_id_json
                    ELSE pending_permission_requests.provider_rpc_id_json
                END,
                provider_routing_json = CASE
                    WHEN excluded.provider_routing_json != '{}' THEN excluded.provider_routing_json
                    ELSE pending_permission_requests.provider_routing_json
                END,
                summary_json = excluded.summary_json",
            params![
                rec.agent_id,
                rec.request_id,
                rec.shim_generation_id,
                rec.source_shim_seq as i64,
                rec.turn_id,
                rec.provider_rpc_id_json,
                rec.provider_routing_json,
                rec.summary_json,
                rec.created_at,
            ],
        )?;
        Ok(())
    }

    fn collect_resolved_permission_ids_for_agent(
        conn: &rusqlite::Connection,
        agent_id: &str,
    ) -> std::collections::HashSet<String> {
        let mut resolved = std::collections::HashSet::new();
        if let Ok(mut stmt) =
            conn.prepare("SELECT request_id FROM resolved_permission_requests WHERE agent_id = ?1")
            && let Ok(rows) = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
        {
            for id in rows.flatten() {
                if !id.is_empty() {
                    resolved.insert(id);
                }
            }
        }
        if let Ok(mut stmt) = conn.prepare(
            "SELECT payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'permission_resolved'",
        ) && let Ok(rows) = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
        {
            for raw in rows.flatten() {
                if let Ok(TimelinePayload::PermissionResolved { request_id, .. }) =
                    serde_json::from_str::<TimelinePayload>(&raw)
                    && !request_id.is_empty()
                {
                    resolved.insert(request_id);
                }
            }
        }
        resolved
    }

    /// Returns `true` when `(agent_id, request_id)` already has a durable terminal resolution in
    /// `resolved_permission_requests` OR `timeline_events` (`permission_resolved`) (R21-03 / R21-04).
    pub fn is_permission_request_resolved(
        &self,
        agent_id: &str,
        request_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        Ok(Self::collect_resolved_permission_ids_for_agent(&conn, agent_id).contains(request_id))
    }

    /// Atomically commit a provider-delivered plan approval in a single SQLite transaction keyed
    /// by `(agent_id, request_id)`:
    /// - If `(agent_id, request_id)` was ALREADY resolved with a different decision (e.g.
    ///   `"cancelled"` on daemon restart vs `"approved"`), returns `Conflict(stored_decision)`
    ///   without mutating `agents.mode_json` or appending events.
    /// - If `(agent_id, request_id)` was ALREADY resolved with the SAME decision, cleans up any
    ///   stale `pending_permission_requests` row and returns `AlreadyCommitted` WITHOUT
    ///   overwriting `agents.mode_json` (preserving any later mode downgrade).
    /// - Otherwise, atomically updates `agents.mode_json` (when `target_mode_if_approve` is
    ///   `Some`), records `resolved_permission_requests` + `PermissionResolved` timeline event,
    ///   deletes `pending_permission_requests`, and clears attention/status.
    #[allow(clippy::too_many_arguments)]
    pub fn commit_plan_approval_atomic(
        &self,
        agent_id: &str,
        request_id: &str,
        decision: &str,
        target_mode_if_approve: Option<&SessionMode>,
        clear_attention: bool,
        set_idle: bool,
    ) -> Result<PlanApprovalCommitOutcome, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        // 1. Check any durable terminal decision inside the SAME transaction.
        let mut existing_decision: Option<String> = tx
            .query_row(
                "SELECT decision FROM resolved_permission_requests
                 WHERE agent_id = ?1 AND request_id = ?2
                 LIMIT 1",
                params![agent_id, request_id],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        if existing_decision.is_none() {
            let mut stmt = tx.prepare(
                "SELECT payload_json FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'permission_resolved'
                 ORDER BY seq DESC",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;
            for raw in rows.flatten() {
                if let Ok(TimelinePayload::PermissionResolved {
                    request_id: rid,
                    decision: stored_dec,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&raw)
                    && rid == request_id
                {
                    let trimmed = stored_dec.trim();
                    if !trimmed.is_empty() {
                        existing_decision = Some(trimmed.to_string());
                        break;
                    }
                }
            }
        }
        if let Some(stored) = existing_decision {
            if !stored.eq_ignore_ascii_case(decision) {
                return Ok(PlanApprovalCommitOutcome::Conflict(stored));
            }
            tx.execute(
                "DELETE FROM pending_permission_requests WHERE agent_id = ?1 AND request_id = ?2",
                params![agent_id, request_id],
            )?;
            tx.commit()?;
            return Ok(PlanApprovalCommitOutcome::AlreadyCommitted);
        }

        // 2. First-time commit: update mode (if approving), record durable resolution + timeline
        //    event, remove pending row, and clear attention/status atomically.
        let mut pre_updated = None;
        if let Some(md) = target_mode_if_approve {
            let mode_json = serde_json::to_string(md)?;
            let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, &["mode"])?;
            tx.execute(
                "UPDATE agents SET mode_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
                params![mode_json, now, agent_id],
            )?;
            let ver = Self::allocate_next_field_version_tx(&tx)?;
            Self::advance_agent_field_version_tx(&tx, agent_id, "mode", ver, &now, "")?;
            let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
            let mut ag = tx
                .query_row(&sql, params![agent_id], map_agent_row)
                .optional()?;
            if let Some(ref mut a) = ag {
                a.queued_prompts = load_queued_prompts_for_agent(&tx, &a.agent_id)?;
            }
            pre_updated = ag;
        }

        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO resolved_permission_requests
                (agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                 provider_rpc_id_json, decision, resolved_at)
             VALUES (?1, ?2, '', 0, NULL, 'null', ?3, ?4)
             ON CONFLICT(agent_id, request_id) DO NOTHING",
            params![agent_id, request_id, decision, now_str],
        )?;
        let (resolved_event, _) = self.append_timeline_event_in_tx(
            &tx,
            agent_id,
            1,
            None,
            TimelinePayload::PermissionResolved {
                request_id: request_id.to_string(),
                decision: decision.to_string(),
            },
        )?;
        tx.execute(
            "DELETE FROM pending_permission_requests WHERE agent_id = ?1 AND request_id = ?2",
            params![agent_id, request_id],
        )?;

        let mut post_updated = None;
        if clear_attention {
            let state_str = serde_json::to_string(&orbit_protocol::AttentionState::None)?
                .trim_matches('"')
                .to_string();
            tx.execute(
                "UPDATE agents SET attention_state = ?1 WHERE agent_id = ?2",
                params![state_str, agent_id],
            )?;
            if set_idle {
                let status_json = serde_json::to_string(&AgentStatus::Idle)?;
                tx.execute(
                    "UPDATE agents SET status_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
                    params![status_json, Utc::now().to_rfc3339(), agent_id],
                )?;
            }
            let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
            let mut ag = tx
                .query_row(&sql, params![agent_id], map_agent_row)
                .optional()?;
            if let Some(ref mut a) = ag {
                a.queued_prompts = load_queued_prompts_for_agent(&tx, &a.agent_id)?;
            }
            post_updated = ag;
        }

        tx.commit()?;
        Ok(PlanApprovalCommitOutcome::Committed {
            pre_updated,
            resolved_event,
            post_updated,
        })
    }

    /// Returns the durable terminal decision recorded for `(agent_id, request_id)` in
    /// `resolved_permission_requests` (primary) or `timeline_events` (`permission_resolved`
    /// fallback), or `Ok(None)` if no terminal resolution exists (R23-02).
    pub fn get_resolved_permission_decision(
        &self,
        agent_id: &str,
        request_id: &str,
    ) -> Result<Option<String>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        if let Ok(Some(decision)) = conn
            .query_row(
                "SELECT decision FROM resolved_permission_requests
                 WHERE agent_id = ?1 AND request_id = ?2
                 LIMIT 1",
                params![agent_id, request_id],
                |r| r.get::<_, String>(0),
            )
            .optional()
        {
            let trimmed = decision.trim();
            if !trimmed.is_empty() {
                return Ok(Some(trimmed.to_string()));
            }
        }
        if let Ok(mut stmt) = conn.prepare(
            "SELECT payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'permission_resolved'
             ORDER BY seq DESC",
        ) && let Ok(rows) = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
        {
            for raw in rows.flatten() {
                if let Ok(TimelinePayload::PermissionResolved {
                    request_id: rid,
                    decision,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&raw)
                    && rid == request_id
                {
                    let trimmed = decision.trim();
                    if !trimmed.is_empty() {
                        return Ok(Some(trimmed.to_string()));
                    }
                }
            }
        }
        Ok(None)
    }

    /// Lists persisted pending permission gates (filtered by `agent_id` when `Some`) in FIFO order
    /// for daemon startup & provider cold-reattach hydration (R20-03 / R21-04).
    ///
    /// Cross-checks `resolved_permission_requests` AND `timeline_events` (`permission_resolved`) so
    /// an already-settled permission request can NEVER be resurrected on startup even after a
    /// partial crash.
    pub fn list_pending_permission_requests(
        &self,
        agent_id: Option<&str>,
    ) -> Result<Vec<StoredPendingPermissionRequest>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut raw_rows = Vec::new();
        if let Some(aid) = agent_id {
            let mut stmt = conn.prepare(
                "SELECT agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                        provider_rpc_id_json, provider_routing_json, summary_json, created_at
                 FROM pending_permission_requests
                 WHERE agent_id = ?1
                 ORDER BY created_at ASC, rowid ASC",
            )?;
            let rows = stmt.query_map(params![aid], |r| {
                Ok(StoredPendingPermissionRequest {
                    agent_id: r.get(0)?,
                    request_id: r.get(1)?,
                    shim_generation_id: r.get(2)?,
                    source_shim_seq: r.get::<_, i64>(3)?.max(0) as u64,
                    turn_id: r.get(4)?,
                    provider_rpc_id_json: r.get(5)?,
                    provider_routing_json: r.get(6)?,
                    summary_json: r.get(7)?,
                    created_at: r.get(8)?,
                })
            })?;
            for row in rows {
                raw_rows.push(row?);
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                        provider_rpc_id_json, provider_routing_json, summary_json, created_at
                 FROM pending_permission_requests
                 ORDER BY created_at ASC, rowid ASC",
            )?;
            let rows = stmt.query_map([], |r| {
                Ok(StoredPendingPermissionRequest {
                    agent_id: r.get(0)?,
                    request_id: r.get(1)?,
                    shim_generation_id: r.get(2)?,
                    source_shim_seq: r.get::<_, i64>(3)?.max(0) as u64,
                    turn_id: r.get(4)?,
                    provider_rpc_id_json: r.get(5)?,
                    provider_routing_json: r.get(6)?,
                    summary_json: r.get(7)?,
                    created_at: r.get(8)?,
                })
            })?;
            for row in rows {
                raw_rows.push(row?);
            }
        }
        let mut resolved_cache: HashMap<String, std::collections::HashSet<String>> = HashMap::new();
        let mut out = Vec::with_capacity(raw_rows.len());
        for row in raw_rows {
            let resolved_set = resolved_cache
                .entry(row.agent_id.clone())
                .or_insert_with(|| {
                    Self::collect_resolved_permission_ids_for_agent(&conn, &row.agent_id)
                });
            if resolved_set.contains(&row.request_id) {
                continue;
            }
            out.push(row);
        }
        Ok(out)
    }

    /// Lists resolved permission identities retained for the active `shim_generation_id` (capped to
    /// the latest 4,096 rows per generation) so lagged-cursor replays reuse the original Orbit
    /// `request_id` and skip reopening resolved gates (R21-03).
    pub fn list_resolved_permission_requests_for_generation(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
    ) -> Result<Vec<StoredResolvedPermissionRequest>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                    provider_rpc_id_json, decision, resolved_at
             FROM resolved_permission_requests
             WHERE agent_id = ?1
               AND (shim_generation_id = ?2 OR shim_generation_id = '' OR ?2 = '')
             ORDER BY rowid DESC
             LIMIT 4096",
        )?;
        let rows = stmt.query_map(params![agent_id, shim_generation_id], |r| {
            Ok(StoredResolvedPermissionRequest {
                agent_id: r.get(0)?,
                request_id: r.get(1)?,
                shim_generation_id: r.get(2)?,
                source_shim_seq: r.get::<_, i64>(3)?.max(0) as u64,
                turn_id: r.get(4)?,
                provider_rpc_id_json: r.get(5)?,
                decision: r.get(6)?,
                resolved_at: r.get(7)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    /// Atomically commits a peer-delivered permission resolution in ONE SQLite transaction
    /// (R21-03 / R21-04):
    /// 1. Records the terminal `(shim_generation_id, source_shim_seq, provider_rpc_id_json) ->
    ///    request_id` identity in `resolved_permission_requests` (so lagged-cursor replays reuse
    ///    the original ID without reopening a gate);
    /// 2. Deletes the active row from `pending_permission_requests` (propagating ANY error!);
    /// 3. Appends `TimelinePayload::PermissionResolved` (exact `request_id` idempotent);
    /// 4. Optionally clears `AttentionState::Permission -> AttentionState::None` on `agents`.
    ///
    /// If ANY step fails, the ENTIRE transaction rolls back and returns `Err(StoreError)`.
    #[allow(clippy::too_many_arguments)]
    pub fn commit_permission_resolution_atomic(
        &self,
        agent_id: &str,
        request_id: &str,
        decision: &str,
        fallback_shim_gen: &str,
        fallback_shim_seq: u64,
        fallback_rpc_id_json: &str,
        clear_attention: bool,
    ) -> Result<(TimelineEvent, bool, Option<AgentSummary>), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;

        let existing: Option<(String, u64, Option<String>, String)> = tx
            .query_row(
                "SELECT shim_generation_id, source_shim_seq, turn_id, provider_rpc_id_json
                 FROM pending_permission_requests
                 WHERE agent_id = ?1 AND request_id = ?2",
                params![agent_id, request_id],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, i64>(1)?.max(0) as u64,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                    ))
                },
            )
            .optional()?;

        let (eff_gen, eff_sseq, eff_tid, eff_rpc_json) = match existing {
            Some((g, s, t, r)) => (
                if !g.is_empty() {
                    g
                } else {
                    fallback_shim_gen.to_string()
                },
                if s > 0 { s } else { fallback_shim_seq },
                t,
                if r != "null" && !r.is_empty() {
                    r
                } else {
                    fallback_rpc_id_json.to_string()
                },
            ),
            None => (
                fallback_shim_gen.to_string(),
                fallback_shim_seq,
                None,
                fallback_rpc_id_json.to_string(),
            ),
        };
        let resolved_at = Utc::now().to_rfc3339();

        tx.execute(
            "INSERT INTO resolved_permission_requests
                (agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                 provider_rpc_id_json, decision, resolved_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(agent_id, request_id) DO UPDATE SET
                shim_generation_id = CASE
                    WHEN excluded.shim_generation_id != '' THEN excluded.shim_generation_id
                    ELSE resolved_permission_requests.shim_generation_id
                END,
                source_shim_seq = CASE
                    WHEN excluded.source_shim_seq > 0 THEN excluded.source_shim_seq
                    ELSE resolved_permission_requests.source_shim_seq
                END,
                turn_id = COALESCE(excluded.turn_id, resolved_permission_requests.turn_id),
                provider_rpc_id_json = CASE
                    WHEN excluded.provider_rpc_id_json != 'null' THEN excluded.provider_rpc_id_json
                    ELSE resolved_permission_requests.provider_rpc_id_json
                END,
                decision = excluded.decision,
                resolved_at = excluded.resolved_at",
            params![
                agent_id,
                request_id,
                eff_gen,
                eff_sseq as i64,
                eff_tid,
                eff_rpc_json,
                decision,
                resolved_at,
            ],
        )?;

        tx.execute(
            "DELETE FROM pending_permission_requests WHERE agent_id = ?1 AND request_id = ?2",
            params![agent_id, request_id],
        )?;

        let agent_exists: bool = tx
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM agents WHERE agent_id = ?1)",
                params![agent_id],
                |r| r.get(0),
            )
            .unwrap_or(false);
        let (ev, mutated) = if agent_exists {
            self.append_timeline_event_in_tx(
                &tx,
                agent_id,
                1,
                eff_tid.as_deref(),
                TimelinePayload::PermissionResolved {
                    request_id: request_id.to_string(),
                    decision: decision.to_string(),
                },
            )?
        } else {
            (
                TimelineEvent {
                    seq: 0,
                    epoch: 1,
                    agent_id: agent_id.to_string(),
                    turn_id: eff_tid.clone(),
                    timestamp: Utc::now(),
                    payload: TimelinePayload::PermissionResolved {
                        request_id: request_id.to_string(),
                        decision: decision.to_string(),
                    },
                },
                false,
            )
        };

        let mut updated_agent: Option<AgentSummary> = None;
        if clear_attention {
            let cur_attn: Option<String> = tx
                .query_row(
                    "SELECT attention_state FROM agents WHERE agent_id = ?1",
                    params![agent_id],
                    |r| r.get(0),
                )
                .optional()?;
            if cur_attn.as_deref() == Some("permission") {
                tx.execute(
                    "UPDATE agents SET attention_state = 'none' WHERE agent_id = ?1",
                    params![agent_id],
                )?;
                let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
                if let Some(mut ag) = tx
                    .query_row(&sql, params![agent_id], map_agent_row)
                    .optional()?
                {
                    ag.queued_prompts = load_queued_prompts_for_agent(&tx, &ag.agent_id)?;
                    updated_agent = Some(ag);
                }
            }
        }

        tx.commit()?;
        Ok((ev, mutated, updated_agent))
    }

    /// Removes a single resolved pending permission gate after the provider confirms wire delivery
    /// (R20-03).
    pub fn delete_pending_permission_request(
        &self,
        agent_id: &str,
        request_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let n = conn.execute(
            "DELETE FROM pending_permission_requests WHERE agent_id = ?1 AND request_id = ?2",
            params![agent_id, request_id],
        )?;
        Ok(n > 0)
    }

    /// Clears all persisted pending and resolved permission records for an agent whose session/shim
    /// was confirmed dead, explicitly stopped, deleted, or freshly started (R20-03 / R21-03).
    pub fn clear_pending_permission_requests_for_agent(
        &self,
        agent_id: &str,
    ) -> Result<usize, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        let n = tx.execute(
            "DELETE FROM pending_permission_requests WHERE agent_id = ?1",
            params![agent_id],
        )?;
        let _ = tx.execute(
            "DELETE FROM resolved_permission_requests WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.commit()?;
        Ok(n)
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
        let Ok(conn) = self.conn.lock() else {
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
        let Ok(conn) = self.conn.lock() else {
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
        let tx = conn.transaction()?;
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
        let tx = conn.transaction()?;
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

    /// Lists all still-queued driver-deferred prompts (`state = 'queued'`) for `agent_id` in exact
    /// priority + FIFO order (`interrupt_replacement` -> `human_steer` -> `queue`, then
    /// `seq_order ASC, rowid ASC`) for cold-reattach hydration across all 6 providers (R15-01).
    pub fn list_driver_deferred_prompts(
        &self,
        agent_id: &str,
    ) -> Result<Vec<StoredDriverDeferredPrompt>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT agent_id, message_id, turn_id, priority_kind, prompt_text,
                    origin_json, behavior_json, message_ids_json, seq_order, created_at
             FROM driver_deferred_prompts
             WHERE agent_id = ?1 AND state = 'queued'
             ORDER BY
               CASE priority_kind
                 WHEN 'interrupt_replacement' THEN 0
                 WHEN 'human_steer' THEN 1
                 ELSE 2
               END ASC,
               seq_order ASC,
               rowid ASC",
        )?;
        let rows = stmt.query_map(params![agent_id], |r| {
            let msg_ids_json: String = r.get(7)?;
            let message_ids: Vec<String> = serde_json::from_str(&msg_ids_json).unwrap_or_default();
            Ok(StoredDriverDeferredPrompt {
                agent_id: r.get(0)?,
                message_id: r.get(1)?,
                turn_id: r.get(2)?,
                priority_kind: r.get(3)?,
                prompt_text: r.get(4)?,
                origin_json: r.get(5)?,
                behavior_json: r.get(6)?,
                message_ids,
                seq_order: r.get(8)?,
                created_at: r.get(9)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    /// Records that `DriverEvent::TurnActivated` (or surviving-shim reconciliation) confirmed
    /// actual peer receipt for `(agent_id, message_id / turn_id)` inside ONE atomic SQLite tx
    /// (R15-01 / R16-02):
    /// - FIRST checks whether `pending_prompt_dispatches` still holds an unfinalized dispatch
    ///   intent for this message/turn (meaning Phase C3a has not run yet):
    ///   - If YES: atomically marks `(agent_id, matched_mid)` in `driver_deferred_prompts` as
    ///     `state = 'activated'` (transitioning any existing `'queued'` row in place rather than
    ///     deleting it!) so Phase C3a sees and consumes the tombstone instead of re-inserting
    ///     `'queued'`;
    ///   - If NO (Phase C3a already finalized): deletes matching rows from `driver_deferred_prompts`.
    pub fn mark_driver_deferred_prompt_activated(
        &self,
        agent_id: &str,
        message_id: Option<&str>,
        turn_id: &str,
    ) -> Result<bool, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        let norm_mid = message_id.map(str::trim).filter(|m| !m.is_empty());
        let pending_mid: Option<String> = if let Some(mid) = norm_mid {
            tx.query_row(
                "SELECT message_id FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND (message_id = ?2 OR turn_id = ?3)
                 LIMIT 1",
                params![agent_id, mid, turn_id],
                |r| r.get(0),
            )
            .optional()?
        } else {
            tx.query_row(
                "SELECT message_id FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND turn_id = ?2
                 LIMIT 1",
                params![agent_id, turn_id],
                |r| r.get(0),
            )
            .optional()?
        };
        if let Some(matched_mid) = pending_mid {
            // Remove any duplicate row for the same turn under a different message_id so ZERO
            // `'queued'` rows remain visible to `list_driver_deferred_prompts`, then upsert the
            // canonical `'activated'` tombstone for `(agent_id, matched_mid)` to be consumed by C3a.
            if let Some(mid) = norm_mid
                && mid != matched_mid
            {
                tx.execute(
                    "DELETE FROM driver_deferred_prompts
                     WHERE agent_id = ?1 AND message_id = ?2",
                    params![agent_id, mid],
                )?;
            }
            if !turn_id.is_empty() {
                tx.execute(
                    "DELETE FROM driver_deferred_prompts
                     WHERE agent_id = ?1 AND turn_id = ?2 AND message_id != ?3",
                    params![agent_id, turn_id, matched_mid],
                )?;
            }
            tx.execute(
                "INSERT INTO driver_deferred_prompts
                    (agent_id, message_id, turn_id, priority_kind, prompt_text, origin_json,
                     behavior_json, message_ids_json, state, seq_order, created_at)
                 VALUES (?1, ?2, ?3, 'queue', '', '\"human\"', '\"steer\"', '[]', 'activated', 0, ?4)
                 ON CONFLICT(agent_id, message_id) DO UPDATE SET
                    turn_id = CASE WHEN excluded.turn_id != '' THEN excluded.turn_id ELSE driver_deferred_prompts.turn_id END,
                    state = 'activated'",
                params![agent_id, matched_mid, turn_id, Utc::now().to_rfc3339()],
            )?;
            tx.commit()?;
            return Ok(true);
        }
        let deleted = if let Some(mid) = norm_mid {
            tx.execute(
                "DELETE FROM driver_deferred_prompts
                 WHERE agent_id = ?1 AND (message_id = ?2 OR (turn_id != '' AND turn_id = ?3))",
                params![agent_id, mid, turn_id],
            )?
        } else if !turn_id.is_empty() {
            tx.execute(
                "DELETE FROM driver_deferred_prompts
                 WHERE agent_id = ?1 AND turn_id = ?2",
                params![agent_id, turn_id],
            )?
        } else {
            0
        };
        tx.commit()?;
        Ok(deleted > 0)
    }

    /// Clears all persisted `driver_deferred_prompts` for `agent_id` (used on explicit hard
    /// `Interrupt` with `preserve_queue == false` that discards driver-internal queues) (R15-01).
    pub fn clear_driver_deferred_prompts(&self, agent_id: &str) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let n = conn.execute(
            "DELETE FROM driver_deferred_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;
        Ok(n)
    }

    /// Phase C3a (R10-03 / R10-04 / R11-03 / R15-01 / R15-05): atomically removes the queued
    /// prompt row (when `queue_id` is provided) and `pending_prompt_dispatches` in ONE SQLite
    /// transaction strictly AFTER Phase C1 (`UserPrompt`) and Phase C2 (strict full replay + exit
    /// buffering) complete.
    ///
    /// In the SAME transaction:
    /// - Reconciles `driver_deferred_prompts` (deleting any `'activated'` tombstone or durably
    ///   inserting `deferred_driver_prompt` as `'queued'` when not yet activated) (R15-01);
    /// - When `retain_cleanup_tombstone` is `true` OR a checkpoint row already exists in
    ///   `pending_turn_replay_checkpoints`, transitions that row to
    ///   `state = 'completed_pending_cleanup'`;
    /// - When `deferred_shim_cursor` is `Some((expected_gen_id, target_seq))` AND zero remaining
    ///   `pending_prompt_dispatches` exist for `agent_id`, commits the generation-conditional
    ///   forward-only shim cursor advancement inside the SAME transaction so any cursor write
    ///   failure rolls back C3a cleanly and any post-C3a crash already has the advanced cursor
    ///   persisted (R15-05).
    ///
    /// Returns `(removed_queue, has_tombstone, cursor_advanced)`.
    #[allow(clippy::too_many_arguments)]
    pub fn finalize_prompt_cleanup_atomic(
        &self,
        agent_id: &str,
        queue_id: Option<&str>,
        message_id: &str,
        turn_id: &str,
        retain_cleanup_tombstone: bool,
        deferred_driver_prompt: Option<&StoredDriverDeferredPrompt>,
        deferred_shim_cursor: Option<(&str, u64)>,
    ) -> Result<(bool, bool, bool), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        let mut removed_queue = false;
        if let Some(qid) = queue_id.map(str::trim).filter(|q| !q.is_empty()) {
            let deleted = tx.execute(
                "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
                params![agent_id, qid],
            )?;
            removed_queue = deleted > 0;
        }
        tx.execute(
            "DELETE FROM pending_prompt_dispatches WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
        )?;
        tx.execute(
            "DELETE FROM pending_turn_replay_tail WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
        )?;
        let already_activated: bool = tx.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM driver_deferred_prompts
                WHERE agent_id = ?1 AND state = 'activated'
                  AND (message_id = ?2 OR turn_id = ?3)
             )",
            params![agent_id, message_id, turn_id],
            |r| r.get(0),
        )?;
        if already_activated {
            tx.execute(
                "DELETE FROM driver_deferred_prompts
                 WHERE agent_id = ?1 AND (message_id = ?2 OR (turn_id != '' AND turn_id = ?3))",
                params![agent_id, message_id, turn_id],
            )?;
        } else if let Some(deferred) = deferred_driver_prompt {
            Self::upsert_driver_deferred_prompt_in_tx(&tx, deferred)?;
        }
        let updated_existing = tx.execute(
            "UPDATE pending_turn_replay_checkpoints
             SET state = ?1
             WHERE agent_id = ?2 AND message_id = ?3",
            params![
                REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP,
                agent_id,
                message_id
            ],
        )?;
        let mut has_tombstone = updated_existing > 0;
        if retain_cleanup_tombstone && !has_tombstone {
            tx.execute(
                "INSERT INTO pending_turn_replay_checkpoints
                    (agent_id, message_id, turn_id, committed_spill_count, committed_byte_offset, state)
                 VALUES (?1, ?2, ?3, 0, 0, ?4)
                 ON CONFLICT(agent_id, message_id) DO UPDATE SET state = excluded.state",
                params![
                    agent_id,
                    message_id,
                    turn_id,
                    REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP
                ],
            )?;
            has_tombstone = true;
        }
        let mut cursor_advanced = false;
        if let Some((expected_gen_id, target_seq)) = deferred_shim_cursor
            && target_seq > 0
        {
            let remaining_pending: i64 = tx.query_row(
                "SELECT COUNT(*) FROM pending_prompt_dispatches WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )?;
            if remaining_pending == 0 {
                cursor_advanced = Self::set_agent_shim_cursor_for_generation_in_tx(
                    &tx,
                    agent_id,
                    expected_gen_id,
                    target_seq,
                )?;
            }
        }
        tx.commit()?;
        Ok((removed_queue, has_tombstone, cursor_advanced))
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

    /// Outcome of an atomic protective queued-prompt commit (`commit_protective_queued_prompt_atomic`).
    /// Note that `on_before_commit` runs BEFORE `tx.commit()`, so if delivery cannot be guaranteed
    /// (closed channel, retired/swapped driver generation), the entire SQLite transaction rolls back
    /// with ZERO visibility to concurrent `SubscribeTimeline` / `fetch_timeline_since` / FTS5 readers.
    pub fn commit_protective_queued_prompt_atomic<E, F>(
        &self,
        req: ProtectiveQueueCommitRequest<'_>,
        on_before_commit: F,
    ) -> Result<ProtectiveQueueCommitOutcome, E>
    where
        E: From<StoreError>,
        F: FnOnce(&TimelineEvent) -> Result<(), E>,
    {
        let ProtectiveQueueCommitRequest {
            agent_id,
            queue_id,
            turn_id,
            message_id,
            visible_text,
            badges,
            tree_oid,
        } = req;
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction().map_err(StoreError::from)?;

        let item_opt = tx
            .query_row(
                "SELECT queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at
                 FROM agent_queued_prompts
                 WHERE agent_id = ?1 AND queue_id = ?2",
                params![agent_id, queue_id],
                map_stored_queued_prompt_row,
            )
            .optional()
            .map_err(StoreError::from)?;
        if item_opt.is_none() {
            return Ok(ProtectiveQueueCommitOutcome::QueueItemMissing);
        }

        tx.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
            params![agent_id, queue_id],
        )
        .map_err(StoreError::from)?;

        let mut duplicate_prompt = false;
        if !message_id.trim().is_empty() {
            let mut dup_stmt = tx
                .prepare(
                    "SELECT payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'user_prompt'",
                )
                .map_err(StoreError::from)?;
            let mut rows = dup_stmt
                .query(params![agent_id])
                .map_err(StoreError::from)?;
            while let Some(row) = rows.next().map_err(StoreError::from)? {
                let payload_str: String = row.get(0).map_err(StoreError::from)?;
                if let Ok(TimelinePayload::UserPrompt {
                    message_id: existing_id,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&payload_str)
                    && existing_id == message_id
                {
                    duplicate_prompt = true;
                    break;
                }
            }
        }
        if duplicate_prompt {
            let now_str = Utc::now().to_rfc3339();
            let none_attention = serde_json::to_string(&orbit_protocol::AttentionState::None)
                .map_err(StoreError::from)?
                .trim_matches('"')
                .to_string();
            tx.execute(
                "UPDATE agents
                 SET attention_state = ?1, last_activity_at = ?2, updated_at = ?2
                 WHERE agent_id = ?3",
                params![none_attention, now_str, agent_id],
            )
            .map_err(StoreError::from)?;
            tx.commit().map_err(StoreError::from)?;
            return Ok(ProtectiveQueueCommitOutcome::DuplicatePrompt);
        }

        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let payload = TimelinePayload::UserPrompt {
            message_id: message_id.to_string(),
            text: visible_text.to_string(),
            badges,
        };
        let payload_json = serde_json::to_string(&payload).map_err(StoreError::from)?;
        {
            let mut ins_stmt = tx
                .prepare_cached(
                    "INSERT INTO timeline_events (epoch, agent_id, turn_id, timestamp, payload_json, event_type, coalesce_key)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                )
                .map_err(StoreError::from)?;
            ins_stmt
                .execute(params![
                    1u32,
                    agent_id,
                    Some(turn_id),
                    now_str,
                    payload_json,
                    "user_prompt",
                    None::<&str>
                ])
                .map_err(StoreError::from)?;
        }
        let seq = tx.last_insert_rowid() as u64;
        search::sync_daemon_fts_upsert(&tx, seq as i64, agent_id, &payload)?;

        if let Some(oid) = tree_oid {
            let prompt_seq_i64 = i64::try_from(seq)
                .map_err(|_| StoreError::InvalidArgument("prompt_seq exceeds i64".into()))?;
            tx.execute(
                "INSERT INTO turn_checkpoints (agent_id, prompt_seq, turn_id, tree_oid, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(agent_id, prompt_seq) DO UPDATE SET
                    turn_id = excluded.turn_id,
                    tree_oid = excluded.tree_oid,
                    created_at = excluded.created_at",
                params![agent_id, prompt_seq_i64, Some(turn_id), oid, now_str],
            )
            .map_err(StoreError::from)?;
        }

        let none_attention = serde_json::to_string(&orbit_protocol::AttentionState::None)
            .map_err(StoreError::from)?
            .trim_matches('"')
            .to_string();
        tx.execute(
            "UPDATE agents
             SET latest_seq = ?1,
                 read_seq = CASE WHEN read_seq < ?1 THEN ?1 ELSE read_seq END,
                 attention_state = ?2,
                 last_activity_at = ?3,
                 updated_at = ?3
             WHERE agent_id = ?4",
            params![seq as i64, none_attention, now_str, agent_id],
        )
        .map_err(StoreError::from)?;

        let ev = TimelineEvent {
            seq,
            epoch: 1,
            agent_id: agent_id.to_string(),
            turn_id: Some(turn_id.to_string()),
            timestamp: now,
            payload,
        };

        // Execute delivery confirmation hook BEFORE committing SQLite so an aborted delivery
        // (closed channel / retired driver) drops `tx` and rolls back with ZERO timeline or FTS5
        // visibility to concurrent subscribers or search queries (R4-03 / R4-04).
        on_before_commit(&ev)?;

        tx.commit().map_err(StoreError::from)?;
        Ok(ProtectiveQueueCommitOutcome::Committed(Box::new(ev)))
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
        let tx = conn.transaction()?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT seq, payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND payload_json LIKE '%\"type\":\"tool_call\"%'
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND (
                    event_type IN (
                        'permission_request',
                        'permission_resolved',
                        'question_request',
                        'question_resolved'
                    )
                    OR (
                        event_type IS NULL
                        AND (
                            payload_json LIKE '%\"type\":\"permission_request\"%'
                            OR payload_json LIKE '%\"type\":\"permission_resolved\"%'
                            OR payload_json LIKE '%\"type\":\"question_request\"%'
                            OR payload_json LIKE '%\"type\":\"question_resolved\"%'
                        )
                    )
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
        let tx = conn.transaction()?;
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
                   AND payload_json LIKE '%\"type\":\"tool_call\"%'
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

    /// Upsert a server-sequenced timeline event into a client's local SQLite replica cache (`0ms` instant load).
    pub fn upsert_replica_timeline_event(&self, ev: &TimelineEvent) -> Result<(), StoreError> {
        self.upsert_replica_timeline_event_for_host("", ev)
    }

    /// Host-aware variant of `upsert_replica_timeline_event` that tags the FTS5 index with `host_id`.
    pub fn upsert_replica_timeline_event_for_host(
        &self,
        host_id: &str,
        ev: &TimelineEvent,
    ) -> Result<(), StoreError> {
        let seq_i64 = i64::try_from(ev.seq)
            .map_err(|_| StoreError::InvalidArgument("sequence number exceeds i64".into()))?;
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let resolved_host = search::resolve_replica_host_id(&tx, host_id, &ev.agent_id);
        let payload_json = serde_json::to_string(&ev.payload)?;
        let ts_str = ev.timestamp.to_rfc3339();
        let event_type = payload_event_type(&ev.payload);
        let ckey = coalesce_key(&ev.payload);

        if let Some(ref key_val) = ckey {
            let boundary_seq =
                query_coalesce_boundary_seq(&tx, false, &ev.agent_id, &ev.payload, Some(ev.seq));
            let superseded_rowids: Vec<i64> = {
                if let Ok(mut sel_stmt) = tx.prepare_cached(
                    "SELECT rowid FROM client_replica_events
                     WHERE agent_id = ?1 AND seq > ?2 AND seq < ?3 AND coalesce_key = ?4",
                ) {
                    sel_stmt
                        .query_map(params![ev.agent_id, boundary_seq, seq_i64, key_val], |r| {
                            r.get::<_, i64>(0)
                        })
                        .ok()
                        .map(|rows| rows.flatten().collect())
                        .unwrap_or_default()
                } else {
                    Vec::new()
                }
            };
            search::delete_replica_fts_by_rowids(&tx, &superseded_rowids)?;
            if let Ok(mut del_stmt) = tx.prepare_cached(
                "DELETE FROM client_replica_events
                 WHERE agent_id = ?1 AND seq > ?2 AND seq < ?3 AND coalesce_key = ?4",
            ) {
                let _ = del_stmt.execute(params![ev.agent_id, boundary_seq, seq_i64, key_val]);
            }
        }

        patch_agent_message_delivery_in_table(&tx, false, &ev.agent_id, &ev.payload)?;

        {
            let mut ins_stmt = tx.prepare_cached(
                "INSERT INTO client_replica_events (agent_id, seq, epoch, turn_id, timestamp, payload_json, event_type, coalesce_key)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(agent_id, seq) DO UPDATE SET
                    payload_json = excluded.payload_json,
                    event_type = excluded.event_type,
                    coalesce_key = excluded.coalesce_key",
            )?;
            ins_stmt.execute(params![
                ev.agent_id,
                seq_i64,
                ev.epoch,
                ev.turn_id,
                ts_str,
                payload_json,
                event_type,
                ckey.as_deref()
            ])?;
        }
        let rowid: i64 = {
            let mut rid_stmt = tx.prepare_cached(
                "SELECT rowid FROM client_replica_events WHERE agent_id = ?1 AND seq = ?2",
            )?;
            rid_stmt.query_row(params![ev.agent_id, seq_i64], |r| r.get(0))?
        };
        search::sync_replica_fts_upsert(
            &tx,
            rowid,
            &resolved_host,
            &ev.agent_id,
            ev.seq,
            &ev.payload,
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Batch-upsert a page of replica timeline events in a single SQLite transaction.
    pub fn upsert_replica_timeline_events_batch(
        &self,
        events: &[TimelineEvent],
    ) -> Result<(), StoreError> {
        self.upsert_replica_timeline_events_batch_for_host("", events)
    }

    /// Host-aware batch-upsert of replica timeline events in a single SQLite transaction.
    pub fn upsert_replica_timeline_events_batch_for_host(
        &self,
        host_id: &str,
        events: &[TimelineEvent],
    ) -> Result<(), StoreError> {
        if events.is_empty() {
            return Ok(());
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut host_cache: HashMap<String, String> = HashMap::new();
        for ev in events {
            let seq_i64 = i64::try_from(ev.seq)
                .map_err(|_| StoreError::InvalidArgument("sequence number exceeds i64".into()))?;
            let resolved_host = if !host_id.is_empty() {
                host_id.to_string()
            } else if let Some(cached) = host_cache.get(&ev.agent_id) {
                cached.clone()
            } else {
                let resolved = search::resolve_replica_host_id(&tx, "", &ev.agent_id);
                host_cache.insert(ev.agent_id.clone(), resolved.clone());
                resolved
            };
            let payload_json = serde_json::to_string(&ev.payload)?;
            let ts_str = ev.timestamp.to_rfc3339();
            let event_type = payload_event_type(&ev.payload);
            let ckey = coalesce_key(&ev.payload);
            if let Some(ref key_val) = ckey {
                let boundary_seq = query_coalesce_boundary_seq(
                    &tx,
                    false,
                    &ev.agent_id,
                    &ev.payload,
                    Some(ev.seq),
                );
                let superseded_rowids: Vec<i64> = {
                    if let Ok(mut sel_stmt) = tx.prepare_cached(
                        "SELECT rowid FROM client_replica_events
                         WHERE agent_id = ?1 AND seq > ?2 AND seq < ?3 AND coalesce_key = ?4",
                    ) {
                        sel_stmt
                            .query_map(params![ev.agent_id, boundary_seq, seq_i64, key_val], |r| {
                                r.get::<_, i64>(0)
                            })
                            .ok()
                            .map(|rows| rows.flatten().collect())
                            .unwrap_or_default()
                    } else {
                        Vec::new()
                    }
                };
                search::delete_replica_fts_by_rowids(&tx, &superseded_rowids)?;
                if let Ok(mut del_stmt) = tx.prepare_cached(
                    "DELETE FROM client_replica_events
                     WHERE agent_id = ?1 AND seq > ?2 AND seq < ?3 AND coalesce_key = ?4",
                ) {
                    let _ = del_stmt.execute(params![ev.agent_id, boundary_seq, seq_i64, key_val]);
                }
            }
            patch_agent_message_delivery_in_table(&tx, false, &ev.agent_id, &ev.payload)?;
            {
                let mut ins_stmt = tx.prepare_cached(
                    "INSERT INTO client_replica_events (agent_id, seq, epoch, turn_id, timestamp, payload_json, event_type, coalesce_key)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                     ON CONFLICT(agent_id, seq) DO UPDATE SET
                        payload_json = excluded.payload_json,
                        event_type = excluded.event_type,
                        coalesce_key = excluded.coalesce_key",
                )?;
                ins_stmt.execute(params![
                    ev.agent_id,
                    seq_i64,
                    ev.epoch,
                    ev.turn_id,
                    ts_str,
                    payload_json,
                    event_type,
                    ckey.as_deref()
                ])?;
            }
            let rowid: i64 = {
                let mut rid_stmt = tx.prepare_cached(
                    "SELECT rowid FROM client_replica_events WHERE agent_id = ?1 AND seq = ?2",
                )?;
                rid_stmt.query_row(params![ev.agent_id, seq_i64], |r| r.get(0))?
            };
            search::sync_replica_fts_upsert(
                &tx,
                rowid,
                &resolved_host,
                &ev.agent_id,
                ev.seq,
                &ev.payload,
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn get_replica_contiguous_seq(&self, agent_id: &str) -> Result<u64, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let seq: Option<i64> = conn
            .query_row(
                "SELECT contiguous_seq FROM client_replica_cursors WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(seq.unwrap_or(0).max(0) as u64)
    }

    pub fn get_replica_has_older(&self, agent_id: &str) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let res: Option<i64> = conn
            .query_row(
                "SELECT has_older FROM client_replica_cursors WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(res.is_some_and(|v| v != 0))
    }

    pub fn set_replica_has_older(&self, agent_id: &str, has_older: bool) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO client_replica_cursors (agent_id, contiguous_seq, has_older)
             VALUES (?1, 0, ?2)
             ON CONFLICT(agent_id) DO UPDATE SET has_older = excluded.has_older",
            params![agent_id, i32::from(has_older)],
        )?;
        Ok(())
    }

    pub fn set_replica_contiguous_seq(&self, agent_id: &str, seq: u64) -> Result<(), StoreError> {
        let seq_i64 = i64::try_from(seq)
            .map_err(|_| StoreError::InvalidArgument("contiguous_seq exceeds i64".into()))?;
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO client_replica_cursors (agent_id, contiguous_seq)
             VALUES (?1, ?2)
             ON CONFLICT(agent_id) DO UPDATE SET contiguous_seq = excluded.contiguous_seq",
            params![agent_id, seq_i64],
        )?;
        Ok(())
    }

    pub fn clear_replica_contiguous_seq(&self, agent_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM client_replica_cursors WHERE agent_id = ?1",
            params![agent_id],
        )?;
        Ok(())
    }

    /// Monotonically advance `contiguous_seq` for `agent_id`.
    /// When `require_event_present` is true, verifies that `(agent_id, seq)` was actually persisted
    /// into `client_replica_events`; if missing (e.g., an earlier replica write failed due to lock
    /// contention), clears the cursor so the next open heals via a full backfill and returns `Ok(false)`.
    pub fn advance_replica_contiguous_seq(
        &self,
        agent_id: &str,
        seq: u64,
        require_event_present: bool,
    ) -> Result<bool, StoreError> {
        if seq == 0 {
            return Ok(false);
        }
        let seq_i64 = i64::try_from(seq)
            .map_err(|_| StoreError::InvalidArgument("contiguous_seq exceeds i64".into()))?;
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        if require_event_present {
            let exists: Option<i64> = conn
                .query_row(
                    "SELECT 1 FROM client_replica_events WHERE agent_id = ?1 AND seq = ?2 LIMIT 1",
                    params![agent_id, seq_i64],
                    |r| r.get(0),
                )
                .optional()?;
            if exists.is_none() {
                let _ = conn.execute(
                    "DELETE FROM client_replica_cursors WHERE agent_id = ?1",
                    params![agent_id],
                );
                return Ok(false);
            }
        }
        conn.execute(
            "INSERT INTO client_replica_cursors (agent_id, contiguous_seq)
             VALUES (?1, ?2)
             ON CONFLICT(agent_id) DO UPDATE SET
                 contiguous_seq = MAX(client_replica_cursors.contiguous_seq, excluded.contiguous_seq)",
            params![agent_id, seq_i64],
        )?;
        Ok(true)
    }

    /// Replace all cached replica events for an agent after an authoritative server-side rewind.
    pub fn replace_replica_timeline(
        &self,
        agent_id: &str,
        events: &[TimelineEvent],
    ) -> Result<(), StoreError> {
        self.replace_replica_timeline_for_host("", agent_id, events)
    }

    /// Host-aware variant of `replace_replica_timeline` that keeps `client_timeline_fts` in sync.
    pub fn replace_replica_timeline_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        events: &[TimelineEvent],
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let resolved_host = search::resolve_replica_host_id(&tx, host_id, agent_id);
        search::delete_replica_fts_for_agent(&tx, agent_id)?;
        tx.execute(
            "DELETE FROM client_replica_events WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_cursors WHERE agent_id = ?1",
            params![agent_id],
        )?;
        for ev in events {
            let seq_i64 = i64::try_from(ev.seq)
                .map_err(|_| StoreError::InvalidArgument("sequence number exceeds i64".into()))?;
            let payload_json = serde_json::to_string(&ev.payload)?;
            let ts_str = ev.timestamp.to_rfc3339();
            let event_type = payload_event_type(&ev.payload);
            let ckey = coalesce_key(&ev.payload);
            tx.execute(
                "INSERT INTO client_replica_events (agent_id, seq, epoch, turn_id, timestamp, payload_json, event_type, coalesce_key)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                params![
                    agent_id,
                    seq_i64,
                    ev.epoch,
                    ev.turn_id,
                    ts_str,
                    payload_json,
                    event_type,
                    ckey.as_deref()
                ],
            )?;
            let rowid = tx.last_insert_rowid();
            search::sync_replica_fts_upsert(
                &tx,
                rowid,
                &resolved_host,
                agent_id,
                ev.seq,
                &ev.payload,
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Read a contiguous slice of timeline events matching a prepared query and byte/count limits.
    fn collect_timeline_rows_budgeted<'a, P>(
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

    pub fn fetch_replica_timeline(
        &self,
        agent_id: &str,
        limit: usize,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE agent_id = ?1
             ORDER BY seq ASC
             LIMIT ?2",
        )?;
        let (events, _) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id, limit as i64],
            limit,
            usize::MAX,
        )?;
        Ok(events)
    }

    /// Fetch the newest `limit` events from the local client replica in ascending `seq` order,
    /// along with `has_older` indicating whether earlier history exists in `client_replica_events`.
    pub fn fetch_replica_timeline_tail(
        &self,
        agent_id: &str,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        let limit = limit.max(1);
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE agent_id = ?1
             ORDER BY seq DESC
             LIMIT ?2",
        )?;
        let (mut events, has_older) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id, fetch_limit],
            limit,
            usize::MAX,
        )?;
        events.reverse();
        Ok((events, has_older))
    }

    /// Fetch up to `limit` events strictly older than `before_seq` from the local client replica
    /// in ascending `seq` order, returning `(events, has_more_older)`.
    pub fn fetch_replica_timeline_before(
        &self,
        agent_id: &str,
        before_seq: u64,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        if before_seq <= 1 {
            return Ok((Vec::new(), false));
        }
        let limit = limit.max(1);
        let before_i64 = i64::try_from(before_seq)
            .map_err(|_| StoreError::InvalidArgument("before_seq exceeds i64".into()))?;
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE agent_id = ?1 AND seq < ?2
             ORDER BY seq DESC
             LIMIT ?3",
        )?;
        let (mut events, has_more_older) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id, before_i64, fetch_limit],
            limit,
            usize::MAX,
        )?;
        events.reverse();
        Ok((events, has_more_older))
    }

    pub fn has_replica_timeline_before(
        &self,
        agent_id: &str,
        before_seq: u64,
    ) -> Result<bool, StoreError> {
        if before_seq <= 1 {
            return Ok(false);
        }
        let before_i64 = i64::try_from(before_seq)
            .map_err(|_| StoreError::InvalidArgument("before_seq exceeds i64".into()))?;
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let found: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM client_replica_events WHERE agent_id = ?1 AND seq < ?2 LIMIT 1",
                params![agent_id, before_i64],
                |row| row.get(0),
            )
            .optional()?;
        Ok(found.is_some())
    }

    /// Fetch the entire locally replicated timeline for an agent without an artificial row cap
    /// (used for full-fidelity conversation export and code-block extraction).
    pub fn fetch_replica_timeline_all(
        &self,
        agent_id: &str,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE agent_id = ?1
             ORDER BY seq ASC",
        )?;
        let rows = stmt.query_map(params![agent_id], |row| {
            let seq = u64::try_from(row.get::<_, i64>(0)?).unwrap_or(0);
            let epoch = row.get::<_, u32>(1)?;
            let ag_id: String = row.get(2)?;
            let turn_id: Option<String> = row.get(3)?;
            let ts_str: String = row.get(4)?;
            let payload_str: String = row.get(5)?;
            Ok((seq, epoch, ag_id, turn_id, ts_str, payload_str))
        })?;
        let mut out = Vec::new();
        for r in rows {
            let (seq, epoch, ag_id, turn_id, ts_str, payload_str) = r?;
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&payload_str) {
                out.push(TimelineEvent {
                    seq,
                    epoch,
                    agent_id: ag_id,
                    turn_id,
                    timestamp: parse_ts(&ts_str),
                    payload,
                });
            }
        }
        Ok(out)
    }

    pub fn upsert_replica_workspaces(
        &self,
        host_id: &str,
        workspaces: &[WorkspaceSummary],
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute(
            "DELETE FROM client_replica_workspaces WHERE host_id = ?1",
            params![host_id],
        )?;
        for ws in workspaces {
            let json = serde_json::to_string(ws)?;
            tx.execute(
                "INSERT INTO client_replica_workspaces (host_id, workspace_id, payload_json)
                 VALUES (?1, ?2, ?3)",
                params![host_id, ws.workspace_id, json],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn upsert_single_replica_workspace(
        &self,
        host_id: &str,
        ws: &WorkspaceSummary,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let json = serde_json::to_string(ws)?;
        conn.execute(
            "INSERT INTO client_replica_workspaces (host_id, workspace_id, payload_json)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(host_id, workspace_id) DO UPDATE SET payload_json = excluded.payload_json",
            params![host_id, ws.workspace_id, json],
        )?;
        Ok(())
    }

    pub fn list_replica_workspaces(
        &self,
        host_id: &str,
    ) -> Result<Vec<WorkspaceSummary>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt =
            conn.prepare("SELECT payload_json FROM client_replica_workspaces WHERE host_id = ?1")?;
        let rows = stmt.query_map(params![host_id], |r| r.get::<_, String>(0))?;
        let mut out = Vec::new();
        for r in rows {
            if let Ok(ws) = serde_json::from_str::<WorkspaceSummary>(&r?) {
                out.push(ws);
            }
        }
        Ok(out)
    }

    pub fn upsert_replica_agents(
        &self,
        host_id: &str,
        agents: &[AgentSummary],
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut existing_ids: Vec<String> = Vec::new();
        let mut existing_human_prompt_by_agent: HashMap<String, DateTime<Utc>> = HashMap::new();
        {
            let mut stmt = tx.prepare_cached(
                "SELECT agent_id, payload_json, last_human_prompt_at
                 FROM client_replica_agents
                 WHERE host_id = ?1",
            )?;
            let rows = stmt.query_map(params![host_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, Option<String>>(2).unwrap_or(None),
                ))
            })?;
            for row in rows {
                let (agent_id, raw_json, col_ts_str) = row?;
                let col_ts = col_ts_str.as_deref().and_then(parse_ts_opt);
                let payload_ts = serde_json::from_str::<AgentSummary>(&raw_json)
                    .ok()
                    .and_then(|a| a.last_human_prompt_at);
                if let Some(prev_ts) = max_opt_utc(col_ts, payload_ts) {
                    existing_human_prompt_by_agent.insert(agent_id.clone(), prev_ts);
                }
                existing_ids.push(agent_id);
            }
        }
        let incoming_ids: HashSet<&str> = agents.iter().map(|a| a.agent_id.as_str()).collect();
        for old_id in &existing_ids {
            if !incoming_ids.contains(old_id.as_str()) {
                search::delete_replica_fts_for_agent(&tx, old_id)?;
                tx.execute(
                    "DELETE FROM client_replica_events WHERE agent_id = ?1",
                    params![old_id],
                )?;
                tx.execute(
                    "DELETE FROM client_replica_cursors WHERE agent_id = ?1",
                    params![old_id],
                )?;
            }
        }
        tx.execute(
            "DELETE FROM client_replica_agents WHERE host_id = ?1",
            params![host_id],
        )?;
        for ag in agents {
            let mut merged = ag.clone();
            let prev_ts = existing_human_prompt_by_agent.get(&ag.agent_id).copied();
            merged.last_human_prompt_at = max_opt_utc(prev_ts, ag.last_human_prompt_at);
            let json = serde_json::to_string(&merged)?;
            let forked_at_i64 = merged.forked_at_seq.and_then(|s| i64::try_from(s).ok());
            tx.execute(
                "INSERT INTO client_replica_agents (
                    host_id, agent_id, payload_json, forked_from_agent_id, forked_at_seq,
                    fast_mode, acp_agent_id, last_human_prompt_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                params![
                    host_id,
                    merged.agent_id,
                    json,
                    merged.forked_from_agent_id,
                    forked_at_i64,
                    i32::from(merged.fast_mode),
                    merged.acp_agent_id,
                    merged.last_human_prompt_at.map(|t| t.to_rfc3339()),
                ],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn upsert_single_replica_agent(
        &self,
        host_id: &str,
        ag: &AgentSummary,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let existing_human_prompt_at = tx
            .query_row(
                "SELECT payload_json, last_human_prompt_at
                 FROM client_replica_agents
                 WHERE host_id = ?1 AND agent_id = ?2",
                params![host_id, ag.agent_id],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, Option<String>>(1).unwrap_or(None),
                    ))
                },
            )
            .optional()?
            .and_then(|(raw_json, col_ts_str)| {
                let col_ts = col_ts_str.as_deref().and_then(parse_ts_opt);
                let payload_ts = serde_json::from_str::<AgentSummary>(&raw_json)
                    .ok()
                    .and_then(|a| a.last_human_prompt_at);
                max_opt_utc(col_ts, payload_ts)
            });
        let mut merged = ag.clone();
        merged.last_human_prompt_at =
            max_opt_utc(existing_human_prompt_at, ag.last_human_prompt_at);
        let json = serde_json::to_string(&merged)?;
        let forked_at_i64 = merged.forked_at_seq.and_then(|s| i64::try_from(s).ok());
        tx.execute(
            "INSERT INTO client_replica_agents (
                host_id, agent_id, payload_json, forked_from_agent_id, forked_at_seq,
                fast_mode, acp_agent_id, last_human_prompt_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                payload_json = excluded.payload_json,
                forked_from_agent_id = excluded.forked_from_agent_id,
                forked_at_seq = excluded.forked_at_seq,
                fast_mode = excluded.fast_mode,
                acp_agent_id = excluded.acp_agent_id,
                last_human_prompt_at = excluded.last_human_prompt_at",
            params![
                host_id,
                merged.agent_id,
                json,
                merged.forked_from_agent_id,
                forked_at_i64,
                i32::from(merged.fast_mode),
                merged.acp_agent_id,
                merged.last_human_prompt_at.map(|t| t.to_rfc3339()),
            ],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn delete_replica_agent(&self, host_id: &str, agent_id: &str) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        search::delete_replica_fts_for_agent(&tx, agent_id)?;
        tx.execute(
            "DELETE FROM client_replica_events WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_cursors WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_agents WHERE host_id = ?1 AND agent_id = ?2",
            params![host_id, agent_id],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn list_replica_agents(&self, host_id: &str) -> Result<Vec<AgentSummary>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT payload_json, fast_mode, acp_agent_id, last_human_prompt_at
             FROM client_replica_agents
             WHERE host_id = ?1",
        )?;
        let rows = stmt.query_map(params![host_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, i32>(1).unwrap_or(0) != 0,
                r.get::<_, Option<String>>(2).unwrap_or(None),
                r.get::<_, Option<String>>(3).unwrap_or(None),
            ))
        })?;
        let mut out = Vec::new();
        for r in rows {
            let (raw_json, fast_col, col_acp_id, col_human_prompt_str) = r?;
            if let Ok(mut ag) = serde_json::from_str::<AgentSummary>(&raw_json) {
                if fast_col {
                    ag.fast_mode = true;
                }
                if ag.acp_agent_id.is_none() {
                    ag.acp_agent_id = col_acp_id;
                }
                let col_ts = col_human_prompt_str.as_deref().and_then(parse_ts_opt);
                ag.last_human_prompt_at = max_opt_utc(ag.last_human_prompt_at, col_ts);
                out.push(ag);
            }
        }
        Ok(out)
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND (event_type = 'assistant_message' OR event_type IS NULL)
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare_cached(
            "SELECT seq, payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type IN ('user_prompt', 'agent_message') ORDER BY seq ASC",
        )?;
        Self::collect_outline_prompts(&mut stmt, agent_id)
    }

    pub fn has_prompt_history(&self, agent_id: &str) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        Ok(conn.query_row("SELECT EXISTS(SELECT 1 FROM timeline_events WHERE agent_id=?1 AND event_type IN ('user_prompt','agent_message'))",
            [agent_id], |row| row.get(0))?)
    }

    /// Read user-prompt and visible direct-agent-dispatch anchors from the local client replica
    /// in chronological order so tail-hydrated stages retain pre-tail outline anchors.
    pub fn fetch_replica_outline_prompts(
        &self,
        agent_id: &str,
    ) -> Result<Vec<TimelineOutlinePrompt>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare_cached(
            "SELECT seq, payload_json FROM client_replica_events
             WHERE agent_id = ?1 AND event_type IN ('user_prompt', 'agent_message') ORDER BY seq ASC",
        )?;
        Self::collect_outline_prompts(&mut stmt, agent_id)
    }

    fn collect_outline_prompts(
        stmt: &mut rusqlite::CachedStatement<'_>,
        agent_id: &str,
    ) -> Result<Vec<TimelineOutlinePrompt>, StoreError> {
        let mut rows = stmt.query([agent_id])?;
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
                    text,
                    permission_context,
                    ..
                }) => TimelineOutlinePrompt::from_agent_message(
                    seq,
                    kind,
                    &text,
                    permission_context.is_some(),
                ),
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
        let limit = limit.max(1);
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM timeline_events
             WHERE agent_id = ?1
             ORDER BY seq DESC
             LIMIT ?2",
        )?;
        let (mut events, has_older) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id, fetch_limit],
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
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
        let tx = conn.transaction()?;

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
        let now_str = Utc::now().to_rfc3339();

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
            search::sync_daemon_fts_upsert(&tx, new_seq_i64, target_agent_id, &row.payload)?;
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

    pub fn get_persistence_ref(&self, agent_id: &str) -> Result<Option<String>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let res: Option<Option<String>> = conn
            .query_row(
                "SELECT persistence_ref FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(res.flatten())
    }

    pub fn upsert_terminal(&self, term: &TerminalSummary) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO terminals (terminal_id, cwd, title, cols, rows, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(terminal_id) DO UPDATE SET
                cols = excluded.cols,
                rows = excluded.rows,
                title = excluded.title",
            params![
                term.terminal_id,
                term.cwd,
                term.title,
                i32::from(term.cols),
                i32::from(term.rows),
                term.created_at.to_rfc3339(),
            ],
        )?;
        Ok(())
    }

    pub fn list_terminals(&self) -> Result<Vec<TerminalSummary>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT terminal_id, cwd, title, cols, rows, created_at
             FROM terminals ORDER BY created_at DESC",
        )?;
        let rows = stmt.query_map([], |row| {
            let ts: String = row.get(5)?;
            Ok(TerminalSummary {
                terminal_id: row.get(0)?,
                cwd: row.get(1)?,
                title: row.get(2)?,
                cols: row.get::<_, u16>(3)?,
                rows: row.get::<_, u16>(4)?,
                created_at: parse_ts(&ts),
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn delete_terminal(&self, terminal_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM terminals WHERE terminal_id = ?1",
            params![terminal_id],
        )?;
        Ok(())
    }

    pub fn upsert_client_host(&self, host: &StoredHostProfile) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let endpoints_json = serde_json::to_string(&host.direct_endpoints)?;
        let meta_json = serde_json::to_string(&host.meta)?;
        conn.execute(
            "INSERT INTO client_hosts (
                host_id, display_name, daemon_pubkey_b64, direct_endpoints_json, relay_url, pairing_secret, mesh_participate, meta_json, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
             ON CONFLICT(host_id) DO UPDATE SET
                display_name = excluded.display_name,
                daemon_pubkey_b64 = excluded.daemon_pubkey_b64,
                direct_endpoints_json = excluded.direct_endpoints_json,
                relay_url = excluded.relay_url,
                pairing_secret = excluded.pairing_secret,
                mesh_participate = excluded.mesh_participate,
                meta_json = excluded.meta_json,
                updated_at = excluded.updated_at",
            params![
                host.host_id,
                host.display_name,
                host.daemon_pubkey_b64,
                endpoints_json,
                host.relay_url,
                self.secrets.seal(&format!("pairing_secret/{}", host.host_id), &host.pairing_secret)?,
                i32::from(host.mesh_participate),
                meta_json,
                Utc::now().to_rfc3339(),
            ],
        )?;
        Ok(())
    }

    pub fn list_client_hosts(&self) -> Result<Vec<StoredHostProfile>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT host_id, display_name, daemon_pubkey_b64, direct_endpoints_json, relay_url, meta_json, pairing_secret, mesh_participate
             FROM client_hosts ORDER BY updated_at DESC",
        )?;
        let rows = stmt.query_map([], |row| {
            let endpoints_str: String = row.get(3)?;
            let meta_opt: Option<String> = row.get(5)?;
            let direct_endpoints: Vec<String> =
                serde_json::from_str(&endpoints_str).unwrap_or_default();
            let meta: StoredHostMeta = meta_opt
                .as_deref()
                .and_then(|s| serde_json::from_str(s).ok())
                .unwrap_or_default();
            let mesh_participate = row.get::<_, i32>(7).unwrap_or(1) != 0;
            Ok(StoredHostProfile {
                host_id: row.get(0)?,
                display_name: row.get(1)?,
                daemon_pubkey_b64: row.get(2)?,
                direct_endpoints,
                relay_url: row.get(4)?,
                pairing_secret: row.get(6)?,
                mesh_participate,
                meta,
            })
        })?;
        rows.map(|row| {
            let mut host = row?;
            host.pairing_secret = self.secrets.open(
                &format!("pairing_secret/{}", host.host_id),
                &host.pairing_secret,
            )?;
            Ok(host)
        })
        .collect()
    }

    pub fn delete_client_host(&self, host_id: &str) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute(
            "DELETE FROM client_pending_outbox WHERE host_id=?1",
            [host_id],
        )?;
        search::delete_replica_fts_and_events_for_host(&tx, host_id)?;
        tx.execute(
            "DELETE FROM client_hosts WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_projects WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_workspaces WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_agents WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_thread_prefs WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn clear_host_replica(&self, host_id: &str) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        search::delete_replica_fts_and_events_for_host(&tx, host_id)?;
        tx.execute(
            "DELETE FROM client_replica_workspaces WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_agents WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_thread_prefs WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn upsert_client_project(&self, proj: &StoredClientProject) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let dirs_json = serde_json::to_string(&proj.directories)?;
        conn.execute(
            "INSERT INTO client_projects (project_id, host_id, name, directories_json, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(project_id) DO UPDATE SET
                host_id = excluded.host_id,
                name = excluded.name,
                directories_json = excluded.directories_json,
                updated_at_ms = excluded.updated_at_ms",
            params![
                proj.project_id,
                proj.host_id,
                proj.name,
                dirs_json,
                proj.updated_at_ms
            ],
        )?;
        Ok(())
    }

    pub fn list_client_projects(&self) -> Result<Vec<StoredClientProject>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT project_id, host_id, name, directories_json, updated_at_ms
             FROM client_projects ORDER BY updated_at_ms DESC",
        )?;
        let rows = stmt.query_map([], |row| {
            let dirs_str: String = row.get(3)?;
            let directories: Vec<String> = serde_json::from_str(&dirs_str).unwrap_or_default();
            Ok(StoredClientProject {
                project_id: row.get(0)?,
                host_id: row.get(1)?,
                name: row.get(2)?,
                directories,
                updated_at_ms: row.get(4)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn delete_client_project(&self, project_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM client_projects WHERE project_id = ?1",
            params![project_id],
        )?;
        Ok(())
    }

    pub fn list_client_thread_prefs(&self) -> Result<Vec<ClientThreadPref>, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             FROM client_thread_prefs
             ORDER BY pinned_order DESC, updated_at_ms DESC",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok(ClientThreadPref {
                host_id: row.get(0)?,
                agent_id: row.get(1)?,
                seen_seq: row.get::<_, i64>(2)?.max(0) as u64,
                is_pinned: row.get::<_, i64>(3)? != 0,
                pinned_order: row.get(4)?,
                updated_at_ms: row.get(5)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn upsert_client_thread_pref(&self, pref: &ClientThreadPref) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO client_thread_prefs (
                host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                seen_seq = excluded.seen_seq,
                is_pinned = excluded.is_pinned,
                pinned_order = excluded.pinned_order,
                updated_at_ms = excluded.updated_at_ms",
            params![
                pref.host_id,
                pref.agent_id,
                pref.seen_seq as i64,
                i32::from(pref.is_pinned),
                pref.pinned_order,
                pref.updated_at_ms,
            ],
        )?;
        Ok(())
    }

    pub fn set_client_thread_seen_seq(
        &self,
        host_id: &str,
        agent_id: &str,
        seen_seq: u64,
        force_reset: bool,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let sql = if force_reset {
            "INSERT INTO client_thread_prefs (
                host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             ) VALUES (?1, ?2, ?3, 0, 0, ?4)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                seen_seq = excluded.seen_seq,
                updated_at_ms = excluded.updated_at_ms"
        } else {
            "INSERT INTO client_thread_prefs (
                host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             ) VALUES (?1, ?2, ?3, 0, 0, ?4)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                seen_seq = MAX(client_thread_prefs.seen_seq, excluded.seen_seq),
                updated_at_ms = MAX(client_thread_prefs.updated_at_ms, excluded.updated_at_ms)"
        };
        conn.execute(sql, params![host_id, agent_id, seen_seq as i64, now_ms])?;
        Ok(())
    }

    pub fn set_client_thread_pinned(
        &self,
        host_id: &str,
        agent_id: &str,
        is_pinned: bool,
        pinned_order: i64,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO client_thread_prefs (
                host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             ) VALUES (?1, ?2, 0, ?3, ?4, ?5)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                is_pinned = excluded.is_pinned,
                pinned_order = excluded.pinned_order,
                updated_at_ms = excluded.updated_at_ms",
            params![
                host_id,
                agent_id,
                i32::from(is_pinned),
                pinned_order,
                now_ms,
            ],
        )?;
        Ok(())
    }

    pub fn migrate_client_thread_pref(
        &self,
        host_id: &str,
        old_agent_id: &str,
        new_agent_id: &str,
    ) -> Result<(), StoreError> {
        if old_agent_id == new_agent_id {
            return Ok(());
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;

        let read_pref = |tx: &rusqlite::Transaction<'_>,
                         aid: &str|
         -> Result<Option<ClientThreadPref>, StoreError> {
            tx.query_row(
                "SELECT host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
                 FROM client_thread_prefs
                 WHERE host_id = ?1 AND agent_id = ?2",
                params![host_id, aid],
                |row| {
                    Ok(ClientThreadPref {
                        host_id: row.get(0)?,
                        agent_id: row.get(1)?,
                        seen_seq: row.get::<_, i64>(2)?.max(0) as u64,
                        is_pinned: row.get::<_, i64>(3)? != 0,
                        pinned_order: row.get(4)?,
                        updated_at_ms: row.get(5)?,
                    })
                },
            )
            .optional()
            .map_err(Into::into)
        };

        let Some(old_pref) = read_pref(&tx, old_agent_id)? else {
            return Ok(());
        };
        let new_pref = read_pref(&tx, new_agent_id)?;
        let merged = match new_pref {
            Some(existing) => ClientThreadPref {
                host_id: host_id.to_string(),
                agent_id: new_agent_id.to_string(),
                seen_seq: existing.seen_seq.max(old_pref.seen_seq),
                is_pinned: existing.is_pinned || old_pref.is_pinned,
                pinned_order: match (existing.is_pinned, old_pref.is_pinned) {
                    (true, true) => existing.pinned_order.max(old_pref.pinned_order),
                    (true, false) => existing.pinned_order,
                    (false, true) => old_pref.pinned_order,
                    (false, false) => 0,
                },
                updated_at_ms: existing.updated_at_ms.max(old_pref.updated_at_ms),
            },
            None => ClientThreadPref {
                host_id: host_id.to_string(),
                agent_id: new_agent_id.to_string(),
                seen_seq: old_pref.seen_seq,
                is_pinned: old_pref.is_pinned,
                pinned_order: old_pref.pinned_order,
                updated_at_ms: old_pref.updated_at_ms,
            },
        };

        tx.execute(
            "INSERT INTO client_thread_prefs (
                host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                seen_seq = excluded.seen_seq,
                is_pinned = excluded.is_pinned,
                pinned_order = excluded.pinned_order,
                updated_at_ms = excluded.updated_at_ms",
            params![
                merged.host_id,
                merged.agent_id,
                merged.seen_seq as i64,
                i32::from(merged.is_pinned),
                merged.pinned_order,
                merged.updated_at_ms,
            ],
        )?;
        tx.execute(
            "DELETE FROM client_thread_prefs WHERE host_id = ?1 AND agent_id = ?2",
            params![host_id, old_agent_id],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn delete_client_thread_pref(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM client_thread_prefs WHERE host_id = ?1 AND agent_id = ?2",
            params![host_id, agent_id],
        )?;
        Ok(())
    }

    pub fn delete_client_thread_prefs_for_host(&self, host_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM client_thread_prefs WHERE host_id = ?1",
            params![host_id],
        )?;
        Ok(())
    }

    /// Passive non-blocking WAL checkpoint safe to invoke when a mobile app enters background.
    pub fn checkpoint_passive(&self) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute_batch("PRAGMA wal_checkpoint(PASSIVE);")?;
        Ok(())
    }

    /// Purge legacy daemon-schema `timeline_events` / `turn_checkpoints` rows that accumulated in
    /// older client replica databases (`desktop-client.sqlite`) before `client_replica_events` was
    /// introduced. Only call this on client-side replica DBs — never on the daemon's `orbit.db`.
    pub fn purge_legacy_client_timeline_events(&self) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let legacy_count: i64 = conn
            .query_row("SELECT COUNT(*) FROM timeline_events", [], |row| row.get(0))
            .unwrap_or(0);
        if legacy_count <= 0 {
            return Ok(0);
        }
        search::clear_daemon_fts(&conn)?;
        conn.execute("DELETE FROM turn_checkpoints", [])?;
        conn.execute("DELETE FROM timeline_events", [])?;
        let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        if legacy_count >= 100 {
            let _ = conn.execute_batch("VACUUM;");
        }
        Ok(legacy_count as usize)
    }
}

fn query_coalesce_boundary_seq(
    tx: &rusqlite::Transaction<'_>,
    is_daemon_table: bool,
    agent_id: &str,
    payload: &TimelinePayload,
    upper_seq: Option<u64>,
) -> i64 {
    let stop_at_tool = matches!(
        payload,
        TimelinePayload::AssistantMessage { .. } | TimelinePayload::AssistantThinking { .. }
    );
    let sql = match (is_daemon_table, stop_at_tool, upper_seq.is_some()) {
        (true, true, true) => {
            "SELECT COALESCE(MAX(seq), 0) FROM timeline_events
             WHERE agent_id = ?1 AND seq < ?2
               AND event_type IN ('user_prompt', 'agent_message', 'tool_call')"
        }
        (true, true, false) => {
            "SELECT COALESCE(MAX(seq), 0) FROM timeline_events
             WHERE agent_id = ?1
               AND event_type IN ('user_prompt', 'agent_message', 'tool_call')"
        }
        (true, false, true) => {
            "SELECT COALESCE(MAX(seq), 0) FROM timeline_events
             WHERE agent_id = ?1 AND seq < ?2
               AND (
                 event_type = 'user_prompt'
                 OR (
                   event_type = 'agent_message'
                   AND COALESCE(json_extract(payload_json, '$.delivery_status'), '') != 'queued'
                   AND json_extract(payload_json, '$.blocking_turn_id') IS NULL
                 )
               )"
        }
        (true, false, false) => {
            "SELECT COALESCE(MAX(seq), 0) FROM timeline_events
             WHERE agent_id = ?1
               AND (
                 event_type = 'user_prompt'
                 OR (
                   event_type = 'agent_message'
                   AND COALESCE(json_extract(payload_json, '$.delivery_status'), '') != 'queued'
                   AND json_extract(payload_json, '$.blocking_turn_id') IS NULL
                 )
               )"
        }
        (false, true, true) => {
            "SELECT COALESCE(MAX(seq), 0) FROM client_replica_events
             WHERE agent_id = ?1 AND seq < ?2
               AND event_type IN ('user_prompt', 'agent_message', 'tool_call')"
        }
        (false, true, false) => {
            "SELECT COALESCE(MAX(seq), 0) FROM client_replica_events
             WHERE agent_id = ?1
               AND event_type IN ('user_prompt', 'agent_message', 'tool_call')"
        }
        (false, false, true) => {
            "SELECT COALESCE(MAX(seq), 0) FROM client_replica_events
             WHERE agent_id = ?1 AND seq < ?2
               AND (
                 event_type = 'user_prompt'
                 OR (
                   event_type = 'agent_message'
                   AND COALESCE(json_extract(payload_json, '$.delivery_status'), '') != 'queued'
                   AND json_extract(payload_json, '$.blocking_turn_id') IS NULL
                 )
               )"
        }
        (false, false, false) => {
            "SELECT COALESCE(MAX(seq), 0) FROM client_replica_events
             WHERE agent_id = ?1
               AND (
                 event_type = 'user_prompt'
                 OR (
                   event_type = 'agent_message'
                   AND COALESCE(json_extract(payload_json, '$.delivery_status'), '') != 'queued'
                   AND json_extract(payload_json, '$.blocking_turn_id') IS NULL
                 )
               )"
        }
    };

    let Ok(mut stmt) = tx.prepare_cached(sql) else {
        return 0;
    };
    if let Some(max_s) = upper_seq {
        stmt.query_row(params![agent_id, max_s as i64], |r| r.get(0))
            .unwrap_or(0)
    } else {
        stmt.query_row(params![agent_id], |r| r.get(0)).unwrap_or(0)
    }
}

fn patch_agent_message_delivery_in_table(
    tx: &rusqlite::Transaction<'_>,
    is_daemon_table: bool,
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
    let select_sql = if is_daemon_table {
        "SELECT seq, payload_json
         FROM timeline_events
         WHERE agent_id = ?1
           AND event_type = 'agent_message'
           AND json_extract(payload_json, '$.message_id') = ?2
         ORDER BY seq DESC
         LIMIT 1"
    } else {
        "SELECT seq, payload_json
         FROM client_replica_events
         WHERE agent_id = ?1
           AND event_type = 'agent_message'
           AND json_extract(payload_json, '$.message_id') = ?2
         ORDER BY seq DESC
         LIMIT 1"
    };
    let existing: Option<(i64, String)> = tx
        .prepare_cached(select_sql)?
        .query_row(params![agent_id, message_id], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .optional()?;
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
        let update_sql = if is_daemon_table {
            "UPDATE timeline_events SET payload_json = ?1 WHERE agent_id = ?2 AND seq = ?3"
        } else {
            "UPDATE client_replica_events SET payload_json = ?1 WHERE agent_id = ?2 AND seq = ?3"
        };
        tx.prepare_cached(update_sql)?
            .execute(params![updated_json, agent_id, target_seq])?;
    }
    Ok(())
}

fn payload_event_type(payload: &TimelinePayload) -> &'static str {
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

fn coalesce_key(payload: &TimelinePayload) -> Option<String> {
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

pub(crate) fn map_workspace_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<WorkspaceSummary> {
    let ts: String = row.get(5)?;
    let archived_opt: Option<String> = row.get(9)?;
    let setup_s: String = row.get(11)?;
    let setup_status = match setup_s.as_str() {
        "running" => WorkspaceSetupStatus::Running,
        "succeeded" => WorkspaceSetupStatus::Succeeded,
        "failed" => WorkspaceSetupStatus::Failed,
        _ => WorkspaceSetupStatus::Idle,
    };
    Ok(WorkspaceSummary {
        workspace_id: row.get(0)?,
        title: row.get(1)?,
        cwd: row.get(2)?,
        git_branch: row.get(3)?,
        is_worktree: row.get::<_, i32>(4)? != 0,
        updated_at: parse_ts(&ts),
        source_cwd: row.get(6)?,
        base_ref: row.get(7)?,
        parent_workspace_id: row.get(8)?,
        archived_at: archived_opt.as_deref().map(parse_ts),
        background: row.get::<_, i32>(10)? != 0,
        setup_status,
        mission_goal: row.get(12).unwrap_or(None),
        project_root: row.get(13).unwrap_or(None),
        board_revision: row.get::<_, i64>(14).unwrap_or(0).max(0) as u64,
        title_locked: row.get::<_, i32>(15).unwrap_or(0) != 0,
        auto_clustered: row.get::<_, i32>(16).unwrap_or(0) != 0,
        is_curated: row.get::<_, i32>(17).unwrap_or(0) != 0,
    })
}

fn table_has_column(conn: &Connection, table: &str, column: &str) -> Result<bool, StoreError> {
    let sql = format!("PRAGMA table_info({table})");
    let mut stmt = conn.prepare(&sql)?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let name: String = row.get(1)?;
        if name.eq_ignore_ascii_case(column) {
            return Ok(true);
        }
    }
    Ok(false)
}

pub(crate) fn map_agent_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<AgentSummary> {
    let provider_str: String = row.get(4)?;
    let mode_str: String = row.get(6)?;
    let status_str: String = row.get(7)?;
    let created_str: String = row.get(10)?;
    let updated_str: String = row.get(11)?;
    let effort_opt_str: Option<String> = row.get(12)?;
    let parent_host_id: Option<String> = row.get(13)?;
    let archived_opt: Option<String> = row.get(14)?;
    let background: bool = row.get::<_, i32>(15)? != 0;
    let auto_archive: bool = row.get::<_, i32>(16)? != 0;
    let profile_id: Option<String> = row.get(17)?;
    let labels_str: String = row.get(18)?;
    let attention_str: String = row.get(19)?;
    let last_activity_opt: Option<String> = row.get(20)?;
    let timeline_epoch: u64 = row.get::<_, i64>(21).unwrap_or(0).max(0) as u64;
    let read_seq: u64 = row.get::<_, i64>(22).unwrap_or(0).max(0) as u64;
    let is_pinned: bool = row.get::<_, i32>(23).unwrap_or(0) != 0;
    let pinned_order: i64 = row.get::<_, i64>(24).unwrap_or(0);
    let handle: Option<String> = row.get(25).unwrap_or(None);
    let cluster_suggestion_opt: Option<String> = row.get(26).unwrap_or(None);
    let task_summary: Option<String> = row.get(27).unwrap_or(None);
    let forked_from_agent_id: Option<String> = row.get(28).unwrap_or(None);
    let forked_at_seq: Option<u64> = row
        .get::<_, Option<i64>>(29)
        .unwrap_or(None)
        .filter(|&v| v >= 0)
        .map(|v| v as u64);
    let fast_mode: bool = row.get::<_, i32>(30).unwrap_or(0) != 0;
    let acp_agent_id: Option<String> = row.get(31).unwrap_or(None);
    let last_human_prompt_opt: Option<String> = row.get(32).unwrap_or(None);

    let provider: ProviderKind =
        serde_json::from_str(&provider_str).unwrap_or(ProviderKind::Antigravity);
    let effort: Option<ReasoningEffort> = effort_opt_str
        .as_deref()
        .and_then(|s| serde_json::from_str(s).ok());
    let mode: SessionMode = serde_json::from_str(&mode_str).unwrap_or(SessionMode::Default);
    let status: AgentStatus = serde_json::from_str(&status_str).unwrap_or(AgentStatus::Closed);
    let labels: HashMap<String, String> = serde_json::from_str(&labels_str).unwrap_or_default();
    let attention = crate::workspace_sync::attention_state_from_str(&attention_str);
    let cluster_suggestion: Option<WorkspaceClusterSuggestion> = cluster_suggestion_opt
        .as_deref()
        .and_then(|s| serde_json::from_str(s).ok());

    Ok(AgentSummary {
        agent_id: row.get(0)?,
        workspace_id: row.get(1)?,
        cwd: row.get(2)?,
        title: row.get(3)?,
        provider,
        model: row.get(5)?,
        effort,
        fast_mode,
        mode,
        status,
        parent_agent_id: row.get(8)?,
        parent_host_id,
        latest_seq: row.get::<_, i64>(9)? as u64,
        timeline_epoch,
        created_at: parse_ts(&created_str),
        updated_at: parse_ts(&updated_str),
        archived_at: archived_opt.as_deref().map(parse_ts),
        background,
        auto_archive,
        profile_id,
        labels,
        attention,
        last_activity_at: last_activity_opt.as_deref().map(parse_ts),
        last_human_prompt_at: last_human_prompt_opt.as_deref().and_then(parse_ts_opt),
        queued_prompts: Vec::new(),
        read_seq,
        is_pinned,
        pinned_order,
        handle,
        cluster_suggestion,
        task_summary,
        forked_from_agent_id,
        forked_at_seq,
        acp_agent_id,
        has_pending_async_work: false,
    })
}

/// Idempotently add a nullable/defaulted column by inspecting `PRAGMA table_info(<table>)` first.
/// Never bumps `PRAGMA user_version` so parallel feature branches merge cleanly in any order.
pub(crate) fn ensure_table_column(
    conn: &Connection,
    table: &str,
    column: &str,
    column_def: &str,
) -> Result<(), StoreError> {
    if !table_has_column(conn, table, column)? {
        let alter_sql = format!("ALTER TABLE {table} ADD COLUMN {column} {column_def}");
        conn.execute(&alter_sql, [])?;
    }
    Ok(())
}

pub(crate) fn parse_ts_opt(raw: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(raw.trim())
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
}

fn max_opt_utc(a: Option<DateTime<Utc>>, b: Option<DateTime<Utc>>) -> Option<DateTime<Utc>> {
    match (a, b) {
        (Some(x), Some(y)) => Some(x.max(y)),
        (Some(x), None) => Some(x),
        (None, Some(y)) => Some(y),
        (None, None) => None,
    }
}

fn advance_agent_human_prompt_at_conn(
    conn: &Connection,
    agent_id: &str,
    at: DateTime<Utc>,
) -> Result<DateTime<Utc>, StoreError> {
    let existing: Option<DateTime<Utc>> = conn
        .query_row(
            "SELECT last_human_prompt_at FROM agents WHERE agent_id = ?1",
            params![agent_id],
            |r| r.get::<_, Option<String>>(0),
        )
        .optional()?
        .flatten()
        .as_deref()
        .and_then(parse_ts_opt);
    let effective = match existing {
        Some(prev) => prev.max(at),
        None => at,
    };
    conn.execute(
        "UPDATE agents SET last_human_prompt_at = ?1 WHERE agent_id = ?2",
        params![effective.to_rfc3339(), agent_id],
    )?;
    Ok(effective)
}

type StoredUserPromptMatch = (Option<String>, String, Vec<PromptBadge>, DateTime<Utc>);

fn find_user_prompt_by_message_id_conn(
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

const LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY: &str = "backfill_last_human_prompt_at_v1";

/// Heuristic filter for legacy `TimelinePayload::UserPrompt` events emitted by pre-upgrade daemon
/// versions before prompt origin was persisted: excludes the built-in startup auto-resume text
/// (`default_resume_prompt()` = `"Resume working."`), synthetic plan-approval follow-up texts,
/// empty prompts, and the first (`initial_prompt`) entry on subagents / background automations.
///
/// Limitation: custom user-configured `resume_prompt` strings or legacy MCP-originated prompts
/// that used arbitrary text cannot be distinguished retroactively without an origin column; those
/// sessions still stabilize immediately on the next genuine human prompt.
fn is_legacy_synthetic_user_prompt(
    payload_json: &str,
    is_first_prompt_for_agent: bool,
    is_automated_or_subagent: bool,
) -> bool {
    if is_automated_or_subagent && is_first_prompt_for_agent {
        return true;
    }
    let Ok(TimelinePayload::UserPrompt { text, .. }) =
        serde_json::from_str::<TimelinePayload>(payload_json)
    else {
        return true;
    };
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return true;
    }
    matches!(
        trimmed,
        "Resume working."
            | "Approved edited plan and started build."
            | "Approved plan and started build."
            | "Requested plan changes using edited draft."
            | "Requested changes to the plan."
    ) || trimmed.starts_with("Approved edited plan and started build: ")
        || trimmed.starts_with("Approved plan and started build: ")
        || trimmed.starts_with("Requested plan changes (with edits): ")
        || trimmed.starts_with("Requested changes to the plan: ")
        || trimmed.starts_with("Requested plan changes: ")
}

/// One-time migration backfill for pre-existing sessions: restores `agents.last_human_prompt_at`
/// from the latest non-synthetic persisted `timeline_events (event_type = 'user_prompt')` or
/// pending `agent_queued_prompts` timestamp. Sessions with no qualifying human prompts remain
/// `NULL` (so clients fall back to immutable `created_at` instead of jumping with `updated_at`).
///
/// Gated by `host_kv` so post-upgrade sessions intentionally left `NULL` (e.g., automated or
/// system-resumed sessions) are never retroactively stamped on future daemon restarts.
fn backfill_last_human_prompt_at(conn: &mut Connection) -> Result<(), StoreError> {
    let already_done: Option<String> = conn
        .query_row(
            "SELECT value_json FROM host_kv WHERE key = ?1",
            params![LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY],
            |r| r.get(0),
        )
        .optional()?;
    if already_done.is_some() {
        return Ok(());
    }

    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut max_by_agent: HashMap<String, DateTime<Utc>> = HashMap::new();
    let mut seen_first_prompt: HashSet<String> = HashSet::new();

    {
        let mut stmt = tx.prepare(
            "SELECT t.agent_id, t.timestamp, t.payload_json,
                    (a.background != 0 OR a.parent_agent_id IS NOT NULL) AS is_auto_or_sub
             FROM timeline_events t
             JOIN agents a ON a.agent_id = t.agent_id
             WHERE t.event_type = 'user_prompt'
             ORDER BY t.agent_id ASC, t.seq ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)? != 0,
            ))
        })?;
        for row in rows.flatten() {
            let (agent_id, ts_str, payload_json, is_auto_or_sub) = row;
            let is_first = seen_first_prompt.insert(agent_id.clone());
            if is_legacy_synthetic_user_prompt(&payload_json, is_first, is_auto_or_sub) {
                continue;
            }
            if let Some(ts) = parse_ts_opt(&ts_str) {
                max_by_agent
                    .entry(agent_id)
                    .and_modify(|cur| {
                        if ts > *cur {
                            *cur = ts;
                        }
                    })
                    .or_insert(ts);
            }
        }
    }

    {
        let mut stmt = tx.prepare("SELECT agent_id, created_at FROM agent_queued_prompts")?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        for row in rows.flatten() {
            if let Some(ts) = parse_ts_opt(&row.1) {
                max_by_agent
                    .entry(row.0)
                    .and_modify(|cur| {
                        if ts > *cur {
                            *cur = ts;
                        }
                    })
                    .or_insert(ts);
            }
        }
    }

    {
        let mut upd = tx.prepare(
            "UPDATE agents
             SET last_human_prompt_at = ?1
             WHERE agent_id = ?2 AND last_human_prompt_at IS NULL",
        )?;
        for (agent_id, ts) in max_by_agent {
            upd.execute(params![ts.to_rfc3339(), agent_id])?;
        }
    }

    let now_ms = Utc::now().timestamp_millis();
    tx.execute(
        "INSERT OR REPLACE INTO host_kv (key, value_json, updated_at_ms) VALUES (?1, '\"1\"', ?2)",
        params![LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY, now_ms],
    )?;
    tx.commit()?;
    Ok(())
}

fn map_stored_queued_prompt_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<StoredQueuedPrompt> {
    let badges_str: String = row.get(5)?;
    let created_str: String = row.get(6)?;
    let badges: Vec<PromptBadge> = serde_json::from_str(&badges_str).unwrap_or_default();
    Ok(StoredQueuedPrompt {
        queue_id: row.get(0)?,
        agent_id: row.get(1)?,
        sort_order: row.get(2)?,
        wire_prompt: row.get(3)?,
        display_prompt: row.get(4)?,
        badges,
        created_at: parse_ts(&created_str),
    })
}

pub(crate) fn load_queued_prompts_for_agent(
    conn: &Connection,
    agent_id: &str,
) -> Result<Vec<QueuedPromptView>, StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT queue_id, display_prompt, badges_json, created_at
         FROM agent_queued_prompts
         WHERE agent_id = ?1
         ORDER BY sort_order ASC, rowid ASC",
    )?;
    let rows = stmt
        .query_map(params![agent_id], |row| {
            let badges_str: String = row.get(2)?;
            let created_str: String = row.get(3)?;
            Ok(QueuedPromptView {
                queue_id: row.get(0)?,
                display_text: row.get(1)?,
                badges: serde_json::from_str(&badges_str).unwrap_or_default(),
                created_at: parse_ts(&created_str),
            })
        })?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(rows)
}

pub(crate) fn load_all_queued_prompts_grouped(
    conn: &Connection,
) -> Result<HashMap<String, Vec<QueuedPromptView>>, StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT agent_id, queue_id, display_prompt, badges_json, created_at
         FROM agent_queued_prompts
         ORDER BY sort_order ASC, rowid ASC",
    )?;
    let mut grouped: HashMap<String, Vec<QueuedPromptView>> = HashMap::new();
    let rows = stmt.query_map([], |row| {
        let agent_id: String = row.get(0)?;
        let badges_str: String = row.get(3)?;
        let created_str: String = row.get(4)?;
        Ok((
            agent_id,
            QueuedPromptView {
                queue_id: row.get(1)?,
                display_text: row.get(2)?,
                badges: serde_json::from_str(&badges_str).unwrap_or_default(),
                created_at: parse_ts(&created_str),
            },
        ))
    })?;
    for entry in rows {
        let (agent_id, item) = entry?;
        grouped.entry(agent_id).or_default().push(item);
    }
    Ok(grouped)
}

pub(crate) fn parse_ts(s: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(s)
        .map(|dt| dt.with_timezone(&Utc))
        .unwrap_or_else(|_| Utc::now())
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::AttentionState;

    #[test]
    fn composer_draft_roundtrip_and_delete() {
        let path = std::env::temp_dir().join(format!("orbit-drafts-{}.db", uuid::Uuid::new_v4()));
        let key = "host-a::agent";
        let other = "host-b::agent";
        let draft = serde_json::json!({"text": "长草稿".repeat(50_000)}).to_string();
        {
            let store = OrbitStore::open(&path).expect("open");
            store.set_composer_draft(key, "{}", 1).expect("seed");
            store
                .set_composer_draft(other, "{}", 1)
                .expect("other host");
            store.set_composer_draft(key, &draft, 2).expect("overwrite");
        }
        let store = OrbitStore::open(&path).expect("reopen");
        assert_eq!(store.get_composer_draft(key).expect("get"), Some(draft));
        store.delete_composer_draft(key).expect("delete");
        assert_eq!(store.get_composer_draft(key).expect("deleted"), None);
        assert_eq!(
            store
                .get_composer_draft(other)
                .expect("other host")
                .as_deref(),
            Some("{}")
        );
        drop(store);
        std::fs::remove_file(path).expect("remove test database");
    }

    #[test]
    fn sqlite_wal_timeline_cursor_catchup_and_coalescing() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();

        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "orbit".into(),
                cwd: "/workspace/orbit".into(),
                git_branch: Some("main".into()),
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");

        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_1".into(),
                    workspace_id: "ws_1".into(),
                    cwd: "/workspace/orbit".into(),
                    title: "Build Daemon".into(),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: Some(ReasoningEffort::High),
                    fast_mode: false,
                    mode: SessionMode::AcceptEdits,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                Some("session_abc"),
            )
            .expect("upsert agent");

        let e1 = store
            .append_timeline_event(
                "ag_1",
                1,
                Some("turn_1"),
                TimelinePayload::UserPrompt {
                    message_id: "m1".into(),
                    text: "Hello Orbit".into(),
                    badges: Vec::new(),
                },
            )
            .expect("append e1");
        let e2 = store
            .append_timeline_event(
                "ag_1",
                1,
                Some("turn_1"),
                TimelinePayload::AssistantMessage {
                    item_id: "a1".into(),
                    text: "Ready".into(),
                    streaming: true,
                },
            )
            .expect("append e2");
        let e3 = store
            .append_timeline_event(
                "ag_1",
                1,
                Some("turn_1"),
                TimelinePayload::AssistantMessage {
                    item_id: "a1".into(),
                    text: "Ready in Rust!".into(),
                    streaming: false,
                },
            )
            .expect("append e3");

        assert!(e3.seq > e2.seq && e2.seq > e1.seq);

        let (all, _) = store.fetch_timeline_since("ag_1", 0, 50).expect("catchup");
        // Partial streaming row e2 was superseded by e3!
        assert_eq!(all.len(), 2);
        assert_eq!(all[1].seq, e3.seq);
    }

    #[test]
    fn orchestration_tables_soft_archive_detach_and_receipts() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        let ws = WorkspaceSummary {
            workspace_id: "ws_orch".into(),
            title: "orch".into(),
            cwd: "/tmp/orch".into(),
            git_branch: Some("feat/orch".into()),
            is_worktree: true,
            updated_at: now,
            source_cwd: Some("/tmp/src".into()),
            base_ref: Some("origin/main".into()),
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        };
        store.upsert_workspace(&ws).expect("upsert ws");

        let mut parent = AgentSummary {
            agent_id: "ag_parent".into(),
            workspace_id: "ws_orch".into(),
            cwd: "/tmp/orch".into(),
            title: "Parent Lead".into(),
            provider: ProviderKind::ClaudeCode,
            model: Some("claude-opus".into()),
            effort: Some(ReasoningEffort::High),
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status: AgentStatus::Running {
                turn_id: "t1".into(),
            },
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::Finished,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
        };
        store.upsert_agent(&parent, Some("ref_p")).expect("parent");

        let mut child = parent.clone();
        child.agent_id = "ag_child".into();
        child.title = "Child Worker".into();
        child.parent_agent_id = Some("ag_parent".into());
        child
            .labels
            .insert("orbit.open_tab.desktop".into(), "true".into());
        store.upsert_agent(&child, Some("ref_c")).expect("child");

        // Detach strips parent & open_tab labels
        store.detach_agent("ag_child").expect("detach");
        let detached = store.get_agent("ag_child").expect("get").expect("some");
        assert!(detached.parent_agent_id.is_none());
        assert!(!detached.labels.contains_key("orbit.open_tab.desktop"));

        // Soft archive normalizes running -> closed, hides from default list, and preserves events
        store.archive_agent_soft("ag_parent").expect("soft archive");
        let archived = store.get_agent("ag_parent").expect("get").expect("some");
        assert!(archived.archived_at.is_some());
        assert_eq!(archived.status, AgentStatus::Closed);
        assert_eq!(archived.attention, AttentionState::None);
        assert_eq!(store.list_agents(None).expect("active").len(), 1);
        assert_eq!(
            store
                .list_agents_filtered(None, true, true, None)
                .expect("all")
                .len(),
            2
        );
        store.unarchive_agent("ag_parent").expect("unarchive");
        assert_eq!(store.list_agents(None).expect("active again").len(), 2);

        // Finish subscriptions
        let sub = StoredFinishSubscription {
            id: "fs_1".into(),
            caller_agent_id: "ag_parent".into(),
            child_agent_id: "ag_child".into(),
            target_host_id: Some("host_b".into()),
            require_parent_owner: true,
            delivered_perm_ids: Vec::new(),
            created_at: now,
        };
        store.upsert_finish_subscription(&sub).expect("upsert sub");
        assert!(
            store
                .has_finish_subscriptions_for_caller("ag_parent")
                .expect("has sub")
        );
        store
            .mark_finish_subscription_perm_delivered("fs_1", "perm_42")
            .expect("mark perm");
        let subs = store.list_finish_subscriptions().expect("list subs");
        assert_eq!(subs[0].delivered_perm_ids, vec!["perm_42".to_string()]);

        // Profiles
        let profile = orbit_protocol::AgentProfile {
            profile_id: "prof_rev".into(),
            name: "Independent Reviewer".into(),
            provider: ProviderKind::Codex,
            acp_agent_id: None,
            model: Some("gpt-5.4".into()),
            effort: Some(ReasoningEffort::Xhigh),
            fast_mode: true,
            mode: SessionMode::Plan,
            when_to_use: "Review diffs independently without editing files".into(),
            system_prompt_append: Some("Never edit files.".into()),
            mcp_policy: orbit_protocol::McpToolPolicy {
                enabled: true,
                disabled_tools: vec!["create_agent".into()],
                ..orbit_protocol::McpToolPolicy::default()
            },
            created_at: now,
            updated_at: now,
        };
        store.upsert_profile(&profile).expect("upsert profile");
        assert_eq!(
            store
                .get_profile_by_name("independent reviewer")
                .expect("by name")
                .expect("found")
                .profile_id,
            "prof_rev"
        );

        // Idempotency receipts
        assert_eq!(
            store
                .check_or_reserve_receipt("create_agent", "k1", "hash_a")
                .expect("reserve"),
            ReceiptOutcome::Reserved
        );
        assert_eq!(
            store
                .check_or_reserve_receipt("create_agent", "k1", "hash_b")
                .expect("conflict"),
            ReceiptOutcome::Conflict
        );
        assert_eq!(
            store
                .check_or_reserve_receipt("create_agent", "k1", "hash_a")
                .expect("pending"),
            ReceiptOutcome::PendingInFlight
        );
        store
            .commit_receipt("create_agent", "k1", "{\"agent_id\":\"ag_99\"}")
            .expect("commit");
        assert_eq!(
            store
                .check_or_reserve_receipt("create_agent", "k1", "hash_a")
                .expect("committed"),
            ReceiptOutcome::Committed("{\"agent_id\":\"ag_99\"}".into())
        );

        // Provider subagents
        let psub = orbit_protocol::ProviderSubagentDescriptor {
            subagent_id: "task_1".into(),
            parent_agent_id: "ag_parent".into(),
            parent_subagent_id: None,
            title: "Codebase Explorer".into(),
            subtitle: Some("Claude Sonnet · high".into()),
            model: Some("claude-sonnet-4-6".into()),
            status: orbit_protocol::ProviderSubagentStatus::Running,
            created_at: now,
            updated_at: now,
        };
        store.upsert_provider_subagent(&psub).expect("upsert psub");
        let ev = store
            .append_provider_subagent_event(
                "ag_parent",
                "task_1",
                TimelinePayload::AssistantMessage {
                    item_id: "m1".into(),
                    text: "Scanning files...".into(),
                    streaming: false,
                },
            )
            .expect("append psub ev");
        let (evs, more) = store
            .fetch_provider_subagent_events_since("ag_parent", "task_1", 0, 50)
            .expect("fetch psub");
        assert!(!more);
        assert_eq!(evs.len(), 1);
        assert_eq!(evs[0].seq, ev.seq);

        parent.title = "Updated".into();
        let _ = parent;
    }

    #[test]
    fn rewind_timeline_truncates_events_checkpoints_and_clears_persistence_ref() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();

        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "orbit".into(),
                cwd: "/workspace/orbit".into(),
                git_branch: Some("main".into()),
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");

        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_rw".into(),
                    workspace_id: "ws_1".into(),
                    cwd: "/workspace/orbit".into(),
                    title: "Rewind Test".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                Some("prov_sess_1"),
            )
            .expect("upsert agent");

        let p1 = store
            .append_timeline_event(
                "ag_rw",
                1,
                Some("t1"),
                TimelinePayload::UserPrompt {
                    message_id: "m1".into(),
                    text: "Turn 1".into(),
                    badges: Vec::new(),
                },
            )
            .expect("p1");
        store
            .save_turn_checkpoint("ag_rw", p1.seq, Some("t1"), "tree_aaa")
            .expect("cp1");
        let a1 = store
            .append_timeline_event(
                "ag_rw",
                1,
                Some("t1"),
                TimelinePayload::AssistantMessage {
                    item_id: "a1".into(),
                    text: "Done 1".into(),
                    streaming: false,
                },
            )
            .expect("a1");
        let p2 = store
            .append_timeline_event(
                "ag_rw",
                1,
                Some("t2"),
                TimelinePayload::UserPrompt {
                    message_id: "m2".into(),
                    text: "Turn 2".into(),
                    badges: Vec::new(),
                },
            )
            .expect("p2");
        store
            .save_turn_checkpoint("ag_rw", p2.seq, Some("t2"), "tree_bbb")
            .expect("cp2");
        let _a2 = store
            .append_timeline_event(
                "ag_rw",
                1,
                Some("t2"),
                TimelinePayload::AssistantMessage {
                    item_id: "a2".into(),
                    text: "Done 2".into(),
                    streaming: false,
                },
            )
            .expect("a2");

        // Verify replica replacement too
        store.upsert_replica_timeline_event(&p1).expect("rep p1");
        store.upsert_replica_timeline_event(&p2).expect("rep p2");

        let rewound = store
            .rewind_agent_timeline("ag_rw", p2.seq)
            .expect("rewind")
            .expect("agent exists");
        let updated_agent = rewound.agent;
        let remaining = rewound.events;
        let restored_prompt = rewound.restored_prompt;
        assert_eq!(restored_prompt.as_deref(), Some("Turn 2"));
        assert_eq!(remaining.len(), 2);
        assert_eq!(remaining[0].seq, p1.seq);
        assert_eq!(remaining[1].seq, a1.seq);
        assert_eq!(updated_agent.latest_seq, a1.seq);
        assert_eq!(updated_agent.timeline_epoch, 1);
        assert_eq!(
            store.get_persistence_ref("ag_rw").expect("pref"),
            None,
            "persistence_ref must be cleared after rewind"
        );
        assert_eq!(
            store
                .get_turn_checkpoint("ag_rw", p1.seq)
                .expect("cp1")
                .as_deref(),
            Some("tree_aaa")
        );
        assert_eq!(
            store.get_turn_checkpoint("ag_rw", p2.seq).expect("cp2"),
            None
        );

        store
            .replace_replica_timeline("ag_rw", &remaining)
            .expect("replace replica");
        let rep = store
            .fetch_replica_timeline("ag_rw", 50)
            .expect("fetch replica");
        assert_eq!(rep.len(), 2);
        assert_eq!(rep[1].seq, a1.seq);
    }

    #[test]
    fn purge_legacy_client_timeline_events_preserves_replica_rows() {
        let store = OrbitStore::open_in_memory().expect("mem db");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_leg".into(),
                title: "demo".into(),
                cwd: "/tmp/demo".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_leg".into(),
                    workspace_id: "ws_leg".into(),
                    cwd: "/tmp/demo".into(),
                    title: "Legacy".into(),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                None,
            )
            .expect("ag");

        let ev = store
            .append_timeline_event(
                "ag_leg",
                1,
                None,
                TimelinePayload::UserPrompt {
                    message_id: "m1".into(),
                    text: "legacy row".into(),
                    badges: vec![],
                },
            )
            .expect("append");
        store.upsert_replica_timeline_event(&ev).expect("replica");

        let purged = store.purge_legacy_client_timeline_events().expect("purge");
        assert_eq!(purged, 1);
        assert!(
            store
                .fetch_timeline_from("ag_leg", 0)
                .expect("fetch")
                .is_empty()
        );
        assert_eq!(
            store
                .fetch_replica_timeline("ag_leg", 50)
                .expect("replica")
                .len(),
            1
        );
    }

    #[test]
    fn budgeted_timeline_pagination_and_replica_cursor_reset() {
        let store = OrbitStore::open_in_memory().expect("in-memory store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_pg".into(),
                title: "ws".into(),
                cwd: "/tmp/pg".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_pg".into(),
                    workspace_id: "ws_pg".into(),
                    cwd: "/tmp/pg".into(),
                    title: "Big".into(),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                None,
            )
            .expect("ag");

        let big_text = "x".repeat(2000);
        let mut seqs = Vec::new();
        for idx in 0..5 {
            let ev = store
                .append_timeline_event(
                    "ag_pg",
                    1,
                    None,
                    TimelinePayload::AssistantMessage {
                        item_id: format!("m_{idx}"),
                        text: big_text.clone(),
                        streaming: false,
                    },
                )
                .expect("append");
            seqs.push(ev.seq);
        }

        // Budget of 5000 bytes (~2 events per page) must paginate across multiple chunks
        let (p1, more1) = store
            .fetch_timeline_since_budgeted("ag_pg", 0, 100, 5000)
            .expect("p1");
        assert!(more1);
        assert_eq!(p1.len(), 2);

        let (p2, more2) = store
            .fetch_timeline_since_budgeted("ag_pg", p1[1].seq, 100, 5000)
            .expect("p2");
        assert!(more2);
        assert_eq!(p2.len(), 2);

        let (p3, more3) = store
            .fetch_timeline_since_budgeted("ag_pg", p2[1].seq, 100, 5000)
            .expect("p3");
        assert!(!more3);
        assert_eq!(p3.len(), 1);
        assert_eq!(p3[0].seq, seqs[4]);

        // Even if a single event exceeds max_bytes, at least 1 event is always yielded
        let (oversized, has_more) = store
            .fetch_timeline_since_budgeted("ag_pg", 0, 100, 100)
            .expect("oversized");
        assert_eq!(oversized.len(), 1);
        assert!(has_more);

        // Replica cursor tracks contiguous sync and resets on replace_replica_timeline
        assert_eq!(store.get_replica_contiguous_seq("ag_pg").expect("get"), 0);
        store
            .upsert_replica_timeline_events_batch(&p1)
            .expect("batch");
        assert!(
            store
                .advance_replica_contiguous_seq("ag_pg", p1[1].seq, true)
                .expect("advance present")
        );
        assert_eq!(
            store.get_replica_contiguous_seq("ag_pg").expect("get"),
            p1[1].seq
        );
        // Refuses to advance when target seq was not actually persisted in client_replica_events
        // and clears the cursor to 0 so the next open heals via full catchup.
        assert!(
            !store
                .advance_replica_contiguous_seq("ag_pg", p3[0].seq, true)
                .expect("advance missing")
        );
        assert_eq!(store.get_replica_contiguous_seq("ag_pg").expect("get"), 0);

        store
            .set_replica_contiguous_seq("ag_pg", p1[1].seq)
            .expect("set");
        store.replace_replica_timeline("ag_pg", &[]).expect("wipe");
        assert_eq!(store.get_replica_contiguous_seq("ag_pg").expect("get"), 0);
    }

    #[test]
    fn client_thread_prefs_crud_monotonic_reset_and_migration() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let pref = ClientThreadPref {
            host_id: "h1".into(),
            agent_id: "opt_1".into(),
            seen_seq: 3,
            is_pinned: true,
            pinned_order: 100,
            updated_at_ms: 1000,
        };
        store.upsert_client_thread_pref(&pref).expect("upsert");

        // Monotonic seen_seq ignores smaller values unless force_reset = true
        store
            .set_client_thread_seen_seq("h1", "opt_1", 1, false, 1100)
            .expect("ignore lower seen");
        store
            .set_client_thread_seen_seq("h1", "opt_1", 7, false, 1200)
            .expect("advance seen");

        let prefs = store.list_client_thread_prefs().expect("list");
        assert_eq!(prefs.len(), 1);
        assert_eq!(prefs[0].seen_seq, 7);
        assert!(prefs[0].is_pinned);

        // Migrate opt_1 -> ag_1 merges pinned + max(seen_seq) and deletes opt_1
        store
            .set_client_thread_seen_seq("h1", "ag_1", 10, false, 1300)
            .expect("seed target");
        store
            .migrate_client_thread_pref("h1", "opt_1", "ag_1")
            .expect("migrate");
        let after = store.list_client_thread_prefs().expect("list after");
        assert_eq!(after.len(), 1);
        assert_eq!(after[0].agent_id, "ag_1");
        assert_eq!(after[0].seen_seq, 10);
        assert!(after[0].is_pinned);
        assert_eq!(after[0].pinned_order, 100);

        // force_reset allows rewind to reduce seen_seq
        store
            .set_client_thread_seen_seq("h1", "ag_1", 2, true, 1400)
            .expect("reset");
        let after_reset = store.list_client_thread_prefs().expect("list reset");
        assert_eq!(after_reset[0].seen_seq, 2);

        store
            .set_client_thread_pinned("h1", "ag_1", false, 0, 1500)
            .expect("unpin");
        let after_unpin = store.list_client_thread_prefs().expect("list unpin");
        assert!(!after_unpin[0].is_pinned);

        store
            .delete_client_thread_pref("h1", "ag_1")
            .expect("delete");
        assert!(
            store
                .list_client_thread_prefs()
                .expect("list empty")
                .is_empty()
        );

        store
            .upsert_client_thread_pref(&ClientThreadPref {
                host_id: "h2".into(),
                agent_id: "ag_2".into(),
                seen_seq: 5,
                is_pinned: false,
                pinned_order: 0,
                updated_at_ms: 1600,
            })
            .expect("insert h2");
        store
            .delete_client_thread_prefs_for_host("h2")
            .expect("delete host");
        assert!(
            store
                .list_client_thread_prefs()
                .expect("list after host wipe")
                .is_empty()
        );
    }

    #[test]
    fn queued_prompts_persist_hydrate_fifo_pop_and_clear_on_archive() {
        let store = OrbitStore::open_in_memory().expect("open");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_q".into(),
                title: "Queue WS".into(),
                cwd: "/repo".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_q".into(),
                    workspace_id: "ws_q".into(),
                    cwd: "/repo".into(),
                    title: "Queue Agent".into(),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status: AgentStatus::Running {
                        turn_id: "t1".into(),
                    },
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 1,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                None,
            )
            .expect("agent");

        store
            .enqueue_agent_prompt("ag_q", "q1", "wire 1", "First follow-up", &[])
            .expect("enqueue 1");
        store
            .enqueue_agent_prompt("ag_q", "q2", "wire 2", "Second follow-up", &[])
            .expect("enqueue 2");
        store
            .enqueue_agent_prompt("ag_q", "q3", "wire 3", "Third follow-up", &[])
            .expect("enqueue 3");

        let ag = store.get_agent("ag_q").expect("get").expect("some");
        assert_eq!(ag.queued_prompts.len(), 3);
        assert_eq!(ag.queued_prompts[0].queue_id, "q1");
        assert_eq!(ag.queued_prompts[1].queue_id, "q2");
        assert_eq!(ag.queued_prompts[2].queue_id, "q3");

        let listed = store.list_agents(None).expect("list");
        assert_eq!(listed[0].queued_prompts.len(), 3);

        // Reorder queue: move q3 to front, q2 to back (partial list preserves remaining q2 at tail)
        let changed = store
            .reorder_queued_prompts("ag_q", &["q3".to_string(), "q1".to_string()])
            .expect("reorder");
        assert!(changed);
        let reordered = store.get_agent("ag_q").expect("get").expect("some");
        let ids: Vec<&str> = reordered
            .queued_prompts
            .iter()
            .map(|q| q.queue_id.as_str())
            .collect();
        assert_eq!(ids, vec!["q3", "q1", "q2"]);

        // Reordering with identical order is a no-op
        assert!(
            !store
                .reorder_queued_prompts(
                    "ag_q",
                    &["q3".to_string(), "q1".to_string(), "q2".to_string()]
                )
                .expect("noop reorder")
        );

        // Take specific item out of order (flush now)
        let taken = store
            .take_queued_prompt("ag_q", "q1")
            .expect("take")
            .expect("found q1");
        assert_eq!(taken.wire_prompt, "wire 1");

        // Sync mutations (read cursor, pin, handle, unread, move) must NEVER drop queued prompts!
        let after_read = store
            .mark_agent_read_seq("ag_q", Some(1))
            .expect("mark read")
            .expect("some");
        assert_eq!(after_read.queued_prompts.len(), 2);
        let after_pin = store
            .set_agent_pinned("ag_q", true, Some(100))
            .expect("pin")
            .expect("some");
        assert_eq!(after_pin.queued_prompts.len(), 2);
        let after_unread = store
            .mark_agent_unread("ag_q")
            .expect("unread")
            .expect("some");
        assert_eq!(after_unread.queued_prompts.len(), 2);
        let after_handle = store
            .set_agent_handle("ag_q", Some("lead"))
            .expect("handle")
            .expect("some");
        assert_eq!(after_handle.queued_prompts.len(), 2);

        // Read-only peek must NOT delete q3; take_queued_prompt claims it once atomically
        let peeked = store
            .peek_next_queued_prompt("ag_q")
            .expect("peek")
            .expect("found q3");
        assert_eq!(peeked.queue_id, "q3");
        let peeked_again = store
            .peek_next_queued_prompt("ag_q")
            .expect("peek again")
            .expect("still q3");
        assert_eq!(peeked_again.queue_id, "q3");

        let claimed = store
            .take_queued_prompt("ag_q", "q3")
            .expect("take q3")
            .expect("claimed q3");
        assert_eq!(claimed.queue_id, "q3");
        assert!(
            store
                .take_queued_prompt("ag_q", "q3")
                .expect("second take")
                .is_none(),
            "second take of same queue_id must be idempotent no-op"
        );

        // FIFO pop now gets q2 (remaining item)
        let popped = store
            .pop_next_queued_prompt("ag_q")
            .expect("pop")
            .expect("found q2");
        assert_eq!(popped.queue_id, "q2");

        // Archiving clears remaining queued prompts
        store.archive_agent_soft("ag_q").expect("archive");
        let after_archive = store.get_agent("ag_q").expect("get").expect("some");
        assert!(after_archive.queued_prompts.is_empty());
    }

    #[test]
    fn running_background_tool_calls_list_and_settle_in_place_bump_epoch() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_bg".into(),
                title: "bg".into(),
                cwd: "/repo".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_bg".into(),
                    workspace_id: "ws_bg".into(),
                    cwd: "/repo".into(),
                    title: "BG Test".into(),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                Some("sess_bg"),
            )
            .expect("agent");

        // Stale timer left `running` in Turn 1
        let ev1 = store
            .append_timeline_event(
                "ag_bg",
                1,
                None,
                TimelinePayload::ToolCall {
                    call_id: "wake_tool_57_0".into(),
                    status: ToolCallStatus::Running,
                    detail: ToolCallDetail::Generic {
                        tool_name: "schedule".into(),
                        arguments_json: "{}".into(),
                    },
                    background_task: Some(BackgroundTaskInfo {
                        task_id: Some("sess_bg/task-58".into()),
                        label: Some("Timer: 4m".into()),
                        log_path: None,
                    }),
                },
            )
            .expect("append stale timer");

        // Turn 2 opens with a new user prompt and launches a genuinely live task
        store
            .append_timeline_event(
                "ag_bg",
                1,
                None,
                TimelinePayload::UserPrompt {
                    message_id: "u2".into(),
                    text: "continue".into(),
                    badges: Vec::new(),
                },
            )
            .expect("append prompt");
        let ev3 = store
            .append_timeline_event(
                "ag_bg",
                1,
                None,
                TimelinePayload::ToolCall {
                    call_id: "call_live_1".into(),
                    status: ToolCallStatus::Running,
                    detail: ToolCallDetail::Shell {
                        command: "python run.py".into(),
                        cwd: None,
                        exit_code: None,
                        output_preview: None,
                    },
                    background_task: Some(BackgroundTaskInfo {
                        task_id: Some("sess_bg/task-290".into()),
                        label: Some("python run.py".into()),
                        log_path: None,
                    }),
                },
            )
            .expect("append live task");

        let running = store
            .list_running_background_tool_calls("ag_bg")
            .expect("list running");
        assert_eq!(running.len(), 2);
        assert_eq!(running[0].0, "wake_tool_57_0");
        assert_eq!(running[1].0, "call_live_1");

        // Settle only the stale timer in place -> preserves original `seq`, bumps `timeline_epoch`
        let updated = store
            .settle_timeline_tool_calls_in_place(
                "ag_bg",
                &[("wake_tool_57_0".into(), ToolCallStatus::Completed)],
            )
            .expect("settle in place");
        assert_eq!(updated, 1);

        let ag_after = store.get_agent("ag_bg").expect("get").expect("some");
        assert_eq!(ag_after.timeline_epoch, 1);

        let remaining = store
            .list_running_background_tool_calls("ag_bg")
            .expect("remaining");
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].0, "call_live_1");

        let all_events = store.fetch_timeline_from("ag_bg", 0).expect("fetch all");
        assert_eq!(all_events.len(), 3);
        assert_eq!(all_events[0].seq, ev1.seq);
        assert!(matches!(
            all_events[0].payload,
            TimelinePayload::ToolCall {
                status: ToolCallStatus::Completed,
                ..
            }
        ));
        assert_eq!(all_events[2].seq, ev3.seq);
        assert!(matches!(
            all_events[2].payload,
            TimelinePayload::ToolCall {
                status: ToolCallStatus::Running,
                ..
            }
        ));
    }

    #[test]
    fn shim_cursor_max_turn_segment_step_and_recent_timeline() {
        let store = OrbitStore::open_in_memory().expect("open");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_cur".into(),
                title: "cur".into(),
                cwd: "/tmp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_cur".into(),
                    workspace_id: "ws_cur".into(),
                    cwd: "/tmp".into(),
                    title: "Cursor test".into(),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status: AgentStatus::Running {
                        turn_id: "turn_abc".into(),
                    },
                    parent_agent_id: None,
                    parent_host_id: None,
                    profile_id: None,
                    background: false,
                    auto_archive: false,
                    archived_at: None,
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    task_summary: None,
                    cluster_suggestion: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    labels: Default::default(),
                    latest_seq: 0,
                    timeline_epoch: 0,
                    queued_prompts: vec![],
                    created_at: now,
                    updated_at: now,
                },
                None,
            )
            .expect("upsert");

        assert_eq!(store.get_agent_shim_cursor("ag_cur"), None);
        store.set_agent_shim_cursor("ag_cur", 42).expect("set");
        assert_eq!(store.get_agent_shim_cursor("ag_cur"), Some(42));
        store.set_agent_shim_cursor("ag_cur", 128).expect("update");
        assert_eq!(store.get_agent_shim_cursor("ag_cur"), Some(128));
        store.clear_agent_shim_cursor("ag_cur").expect("clear");
        assert_eq!(store.get_agent_shim_cursor("ag_cur"), None);

        for i in 1..=5 {
            store
                .append_timeline_event(
                    "ag_cur",
                    0,
                    Some("turn_abc"),
                    TimelinePayload::AssistantThinking {
                        item_id: format!("agy_th_turn_abc_{i}"),
                        text: format!("thought {i}"),
                    },
                )
                .expect("append");
        }
        store
            .append_timeline_event(
                "ag_cur",
                0,
                Some("turn_abc"),
                TimelinePayload::AssistantMessage {
                    item_id: "agy_msg_turn_abc_12".into(),
                    text: "latest message".into(),
                    streaming: false,
                },
            )
            .expect("append msg");

        assert_eq!(store.max_turn_segment_step("ag_cur", "turn_abc"), 12);
        assert_eq!(store.max_turn_segment_step("ag_cur", "turn_other"), 0);

        // Multi-provider segment tracking: `pi_msg_`, `opencode_msg_`, `gemini_cli_th_`,
        // `acp_th_`, `acp_msg_`, while ignoring unrelated turns that share a prefix.
        store
            .append_timeline_event(
                "ag_cur",
                0,
                Some("turn_pi"),
                TimelinePayload::AssistantMessage {
                    item_id: "pi_msg_turn_pi_7".into(),
                    text: "pi chunk".into(),
                    streaming: false,
                },
            )
            .expect("append pi msg");
        store
            .append_timeline_event(
                "ag_cur",
                0,
                Some("turn_acp"),
                TimelinePayload::AssistantMessage {
                    item_id: "opencode_msg_turn_acp_9".into(),
                    text: "opencode chunk".into(),
                    streaming: false,
                },
            )
            .expect("append opencode msg");
        store
            .append_timeline_event(
                "ag_cur",
                0,
                Some("turn_acp"),
                TimelinePayload::AssistantThinking {
                    item_id: "gemini_cli_th_turn_acp_15".into(),
                    text: "gemini thought".into(),
                },
            )
            .expect("append gemini th");
        store
            .append_timeline_event(
                "ag_cur",
                0,
                Some("turn_acp_extra"),
                TimelinePayload::AssistantMessage {
                    item_id: "opencode_msg_turn_acp_extra_99".into(),
                    text: "different turn".into(),
                    streaming: false,
                },
            )
            .expect("append extra turn");
        store
            .append_timeline_event(
                "ag_cur",
                0,
                Some("turn_acp_1"),
                TimelinePayload::AssistantThinking {
                    item_id: "acp_th_turn_acp_1_7".into(),
                    text: "acp thought".into(),
                },
            )
            .expect("append acp th");
        store
            .append_timeline_event(
                "ag_cur",
                0,
                Some("turn_acp_1"),
                TimelinePayload::AssistantMessage {
                    item_id: "acp_msg_turn_acp_1_19".into(),
                    text: "acp reply".into(),
                    streaming: false,
                },
            )
            .expect("append acp msg");
        store
            .append_timeline_event(
                "ag_cur",
                0,
                Some("turn_acp_10"),
                TimelinePayload::AssistantMessage {
                    item_id: "acp_msg_turn_acp_10_99".into(),
                    text: "other turn".into(),
                    streaming: false,
                },
            )
            .expect("append other acp turn");

        assert_eq!(store.max_turn_segment_step("ag_cur", "turn_pi"), 7);
        assert_eq!(store.max_turn_segment_step("ag_cur", "turn_acp"), 15);
        assert_eq!(store.max_turn_segment_step("ag_cur", "turn_acp_extra"), 99);
        assert_eq!(store.max_turn_segment_step("ag_cur", "turn_acp_1"), 19);
        assert_eq!(store.max_turn_segment_step("ag_cur", "turn_acp_10"), 99);
        assert_eq!(store.max_turn_segment_step("ag_cur", "turn_abc"), 12);

        let recent = store.fetch_recent_timeline("ag_cur", 2).expect("recent");
        assert_eq!(recent.len(), 2);
        assert!(matches!(
            &recent[0].payload,
            TimelinePayload::AssistantMessage { item_id, .. } if item_id == "acp_msg_turn_acp_1_19"
        ));
        assert!(matches!(
            &recent[1].payload,
            TimelinePayload::AssistantMessage { item_id, .. } if item_id == "acp_msg_turn_acp_10_99"
        ));
    }

    #[test]
    fn clone_timeline_events_up_to_truncates_strictly_and_syncs_fts5() {
        let store = OrbitStore::open_in_memory().expect("open");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_fk".into(),
                title: "fork".into(),
                cwd: "/tmp/fork".into(),
                git_branch: Some("main".into()),
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");

        let mk_ag = |id: &str, from: Option<&str>, at_seq: Option<u64>| AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_fk".into(),
            cwd: "/tmp/fork".into(),
            title: format!("Title {id}"),
            provider: ProviderKind::ClaudeCode,
            model: Some("sonnet".into()),
            effort: Some(ReasoningEffort::High),
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: from.map(ToOwned::to_owned),
            forked_at_seq: at_seq,
            acp_agent_id: None,
            has_pending_async_work: false,
        };

        store
            .upsert_agent(&mk_ag("ag_src", None, None), Some("sess_src"))
            .expect("src");

        let e1 = store
            .append_timeline_event(
                "ag_src",
                1,
                Some("t1"),
                TimelinePayload::UserPrompt {
                    message_id: "m1".into(),
                    text: "AlphaTurnOneToken design question".into(),
                    badges: Vec::new(),
                },
            )
            .expect("e1");
        let e2 = store
            .append_timeline_event(
                "ag_src",
                1,
                Some("t1"),
                TimelinePayload::AssistantMessage {
                    item_id: "a1".into(),
                    text: "AlphaReplyOneToken detailed answer".into(),
                    streaming: false,
                },
            )
            .expect("e2");
        let _e3 = store
            .append_timeline_event(
                "ag_src",
                1,
                Some("t2"),
                TimelinePayload::UserPrompt {
                    message_id: "m2".into(),
                    text: "SecretPostForkTurnTwoToken should never appear in prefix fork".into(),
                    badges: Vec::new(),
                },
            )
            .expect("e3");
        let _e4 = store
            .append_timeline_event(
                "ag_src",
                1,
                Some("t2"),
                TimelinePayload::AssistantMessage {
                    item_id: "a2".into(),
                    text: "SecretPostForkReplyTwoToken also excluded".into(),
                    streaming: false,
                },
            )
            .expect("e4");

        // 1. Mid-thread prefix fork strictly up to e2.seq
        store
            .upsert_agent(&mk_ag("ag_mid", Some("ag_src"), Some(e2.seq)), None)
            .expect("mid");
        let mid_res = store
            .clone_timeline_events_up_to("ag_src", "ag_mid", Some(e2.seq))
            .expect("clone mid");
        assert_eq!(mid_res.copied_count, 2);
        assert!(!mid_res.cloned_full_tail);
        assert_eq!(mid_res.effective_source_seq, Some(e2.seq));
        assert!(mid_res.new_latest_seq > e2.seq);
        let mid_latest = mid_res.new_latest_seq;

        let mid_agent = store.get_agent("ag_mid").expect("get").expect("exists");
        assert_eq!(mid_agent.forked_from_agent_id.as_deref(), Some("ag_src"));
        assert_eq!(mid_agent.forked_at_seq, Some(e2.seq));
        assert_eq!(mid_agent.latest_seq, mid_latest);
        assert_eq!(mid_agent.read_seq, mid_latest);

        let (mid_events, has_more) = store.fetch_timeline_since("ag_mid", 0, 50).expect("fetch");
        assert!(!has_more);
        assert_eq!(mid_events.len(), 2);
        assert!(mid_events[0].seq < mid_events[1].seq);
        assert_eq!(mid_events[1].seq, mid_latest);
        assert!(matches!(
            &mid_events[0].payload,
            TimelinePayload::UserPrompt { text, .. } if text.contains("AlphaTurnOneToken")
        ));
        assert!(matches!(
            &mid_events[1].payload,
            TimelinePayload::AssistantMessage { text, .. } if text.contains("AlphaReplyOneToken")
        ));

        // FTS5 sync: prefix tokens searchable on ag_mid, post-fork tokens strictly NOT in ag_mid
        let alpha_hits = store
            .search_daemon_messages("AlphaReplyOneToken", 20)
            .expect("fts alpha");
        assert!(alpha_hits.iter().any(|h| h.agent_id == "ag_src"));
        assert!(alpha_hits.iter().any(|h| h.agent_id == "ag_mid"));

        let post_hits = store
            .search_daemon_messages("SecretPostForkTurnTwoToken", 20)
            .expect("fts post");
        assert!(post_hits.iter().any(|h| h.agent_id == "ag_src"));
        assert!(!post_hits.iter().any(|h| h.agent_id == "ag_mid"));

        // 2. Full fork (up_to_seq = None) copies all 4 events in exact order
        store
            .upsert_agent(&mk_ag("ag_full", Some("ag_src"), None), None)
            .expect("full");
        let full_res = store
            .clone_timeline_events_up_to("ag_src", "ag_full", None)
            .expect("clone full");
        assert_eq!(full_res.copied_count, 4);
        assert!(full_res.cloned_full_tail);
        assert_eq!(full_res.effective_source_seq, Some(_e4.seq));
        assert!(full_res.new_latest_seq > mid_latest);
        let (full_events, _) = store.fetch_timeline_since("ag_full", 0, 50).expect("fetch");
        assert_eq!(full_events.len(), 4);
        for w in full_events.windows(2) {
            assert!(w[0].seq < w[1].seq);
        }

        // Self-clone rejected cleanly
        assert!(
            store
                .clone_timeline_events_up_to("ag_src", "ag_src", Some(e1.seq))
                .is_err()
        );

        // Replica provenance roundtrip & column persistence
        store
            .upsert_single_replica_agent("host_1", &mid_agent)
            .expect("replica upsert");
        let rep = store.list_replica_agents("host_1").expect("replica list");
        assert_eq!(rep.len(), 1);
        assert_eq!(rep[0].forked_from_agent_id.as_deref(), Some("ag_src"));
        assert_eq!(rep[0].forked_at_seq, Some(e2.seq));
    }

    #[test]
    fn clone_timeline_events_up_to_normalizes_inflight_events_and_tracks_full_tail() {
        let store = OrbitStore::open_in_memory().expect("open");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_norm".into(),
                title: "norm".into(),
                cwd: "/tmp/norm".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");

        let mk_ag = |id: &str| AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_norm".into(),
            cwd: "/tmp/norm".into(),
            title: id.into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
        };
        store
            .upsert_agent(&mk_ag("ag_live_src"), None)
            .expect("src");
        store
            .upsert_agent(&mk_ag("ag_live_fork"), None)
            .expect("fork");

        // 1. UserPrompt
        store
            .append_timeline_event(
                "ag_live_src",
                1,
                Some("t1"),
                TimelinePayload::UserPrompt {
                    message_id: "u1".into(),
                    text: "Run dev server and edit".into(),
                    badges: Vec::new(),
                },
            )
            .expect("prompt");
        // 2. Open Running background ToolCall
        store
            .append_timeline_event(
                "ag_live_src",
                1,
                Some("t1"),
                TimelinePayload::ToolCall {
                    call_id: "call_bg_1".into(),
                    status: ToolCallStatus::Running,
                    detail: orbit_protocol::ToolCallDetail::Shell {
                        command: "npm run dev".into(),
                        cwd: None,
                        exit_code: None,
                        output_preview: None,
                    },
                    background_task: Some(orbit_protocol::BackgroundTaskInfo {
                        task_id: Some("bg_99".into()),
                        label: Some("dev server".into()),
                        log_path: None,
                    }),
                },
            )
            .expect("bg tool");
        // 3. Unresolved PermissionRequest
        store
            .append_timeline_event(
                "ag_live_src",
                1,
                Some("t1"),
                TimelinePayload::PermissionRequest {
                    request_id: "perm_open_1".into(),
                    title: "Run rm -rf".into(),
                    detail: orbit_protocol::ToolCallDetail::Generic {
                        tool_name: "Bash".into(),
                        arguments_json: "{\"command\":\"rm -rf\"}".into(),
                    },
                    allowed_decisions: vec!["allow".into(), "deny".into()],
                    guardian_assessment: None,
                    plan_approval: None,
                },
            )
            .expect("perm req");
        // 4. Streaming AssistantMessage (not yet finalized!)
        store
            .append_timeline_event(
                "ag_live_src",
                1,
                Some("t1"),
                TimelinePayload::AssistantMessage {
                    item_id: "msg_stream_1".into(),
                    text: "StreamingPartialTokenUnique42 in progress reply".into(),
                    streaming: true,
                },
            )
            .expect("streaming reply");
        // 5. Trailing transient StatusChanged::Running
        let last_ev = store
            .append_timeline_event(
                "ag_live_src",
                1,
                Some("t1"),
                TimelinePayload::StatusChanged {
                    status: AgentStatus::Running {
                        turn_id: "t1".into(),
                    },
                },
            )
            .expect("running status");

        // Oversized up_to_seq still reports cloned_full_tail = true and clamps effective_source_seq
        let outcome = store
            .clone_timeline_events_up_to("ag_live_src", "ag_live_fork", Some(last_ev.seq + 500))
            .expect("clone inflight");
        assert!(outcome.cloned_full_tail);
        assert_eq!(outcome.effective_source_seq, Some(last_ev.seq));
        // Unresolved PermissionRequest + trailing StatusChanged::Running were stripped -> 3 rows remain
        assert_eq!(outcome.copied_count, 3);

        let (events, _) = store
            .fetch_timeline_since("ag_live_fork", 0, 50)
            .expect("fetch normalized");
        assert_eq!(events.len(), 3);

        // Running background ToolCall was rewritten to Failed with background_task cleared
        assert!(matches!(
            &events[1].payload,
            TimelinePayload::ToolCall {
                call_id,
                status: ToolCallStatus::Failed,
                background_task: None,
                ..
            } if call_id == "call_bg_1"
        ));
        assert!(
            store
                .list_running_background_tool_calls("ag_live_fork")
                .expect("bg list")
                .is_empty(),
            "forked agent must not inherit running background tool calls"
        );

        // Streaming reply was finalized (`streaming: false`) and indexed in FTS5!
        assert!(matches!(
            &events[2].payload,
            TimelinePayload::AssistantMessage {
                item_id,
                streaming: false,
                ..
            } if item_id == "msg_stream_1"
        ));
        let fts_hits = store
            .search_daemon_messages("StreamingPartialTokenUnique42", 10)
            .expect("fts search finalized stream");
        assert!(
            fts_hits.iter().any(|h| h.agent_id == "ag_live_fork"),
            "finalized streaming reply must be indexed in FTS5 for forked agent"
        );

        // Target agent's forked_at_seq was clamped to actual source max seq inside the transaction
        let forked_ag = store
            .get_agent("ag_live_fork")
            .expect("get")
            .expect("exists");
        assert_eq!(forked_ag.forked_at_seq, Some(last_ev.seq));
    }

    #[test]
    fn idempotent_fork_column_migration_preserves_user_version() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_store_fork_mig_{}_{}",
            std::process::id(),
            Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let db_path = dir.join("orbit.db");

        // Open once (applies all migrations), verify user_version is unchanged (6)
        let store1 = OrbitStore::open(&db_path).expect("open 1");
        let ver1: i64 = {
            let conn = store1.conn.lock().expect("lock");
            assert!(table_has_column(&conn, "agents", "forked_from_agent_id").expect("col"));
            assert!(table_has_column(&conn, "agents", "forked_at_seq").expect("col"));
            assert!(
                table_has_column(&conn, "client_replica_agents", "forked_from_agent_id")
                    .expect("col")
            );
            assert!(
                table_has_column(&conn, "client_replica_agents", "forked_at_seq").expect("col")
            );
            conn.query_row("PRAGMA user_version", [], |r| r.get(0))
                .expect("ver")
        };
        drop(store1);

        // Re-open existing DB -> idempotent migration succeeds cleanly without bumping user_version
        let store2 = OrbitStore::open(&db_path).expect("open 2");
        let ver2: i64 = store2
            .conn
            .lock()
            .expect("lock")
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("ver");
        assert_eq!(ver1, ver2);
        drop(store2);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn fast_mode_migration_idempotency_and_crud_persistence() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("time")
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "orbit_fast_mode_test_{}_{}",
            std::process::id(),
            nanos
        ));
        std::fs::create_dir_all(&dir).expect("create temp dir");
        let db_path = dir.join("orbit.sqlite");

        // 1. Seed a pre-existing database WITHOUT fast_mode columns and with user_version = 6
        {
            let raw = Connection::open(&db_path).expect("open raw");
            raw.execute_batch(
                "
                CREATE TABLE workspaces (
                    workspace_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    cwd TEXT NOT NULL,
                    git_branch TEXT,
                    is_worktree INTEGER NOT NULL DEFAULT 0,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE agents (
                    agent_id TEXT PRIMARY KEY,
                    workspace_id TEXT NOT NULL,
                    cwd TEXT NOT NULL,
                    title TEXT NOT NULL,
                    provider_json TEXT NOT NULL,
                    model TEXT,
                    effort_json TEXT,
                    mode_json TEXT NOT NULL,
                    status_json TEXT NOT NULL,
                    parent_agent_id TEXT,
                    persistence_ref TEXT,
                    latest_seq INTEGER NOT NULL DEFAULT 0,
                    timeline_epoch INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE client_replica_agents (
                    host_id TEXT NOT NULL,
                    agent_id TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    PRIMARY KEY (host_id, agent_id)
                );
                CREATE TABLE agent_profiles (
                    profile_id TEXT PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE,
                    provider_json TEXT NOT NULL,
                    model TEXT,
                    effort_json TEXT,
                    mode_json TEXT NOT NULL,
                    when_to_use TEXT NOT NULL DEFAULT '',
                    system_prompt_append TEXT,
                    mcp_policy_json TEXT NOT NULL DEFAULT '{}',
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                PRAGMA user_version = 6;
                ",
            )
            .expect("seed legacy schema");
        }

        // 2. Open with OrbitStore twice to confirm idempotent PRAGMA table_info migration
        //    and confirm PRAGMA user_version stays 6 (not bumped in parallel with other Wave 2 work).
        let store = OrbitStore::open(&db_path).expect("first open");
        drop(store);
        let store = OrbitStore::open(&db_path).expect("second idempotent open");
        {
            let conn = store.conn.lock().expect("lock");
            let ver: i64 = conn
                .query_row("PRAGMA user_version", [], |r| r.get(0))
                .expect("user_version");
            assert_eq!(ver, 6);
            for tbl in ["agents", "client_replica_agents", "agent_profiles"] {
                let mut stmt = conn
                    .prepare(&format!("PRAGMA table_info({tbl})"))
                    .expect("pragma");
                let has_col = stmt
                    .query_map([], |r| r.get::<_, String>(1))
                    .expect("query")
                    .filter_map(Result::ok)
                    .any(|c| c == "fast_mode");
                assert!(has_col, "missing fast_mode column on {tbl}");
            }
        }

        // 3. Verify CRUD persistence on agents, client_replica_agents, and agent_profiles
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_fast".into(),
                title: "Fast".into(),
                cwd: "/repo".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");

        let ag = AgentSummary {
            agent_id: "ag_fast".into(),
            workspace_id: "ws_fast".into(),
            cwd: "/repo".into(),
            title: "Fast Session".into(),
            provider: ProviderKind::Codex,
            model: Some("gpt-5.4".into()),
            effort: Some(ReasoningEffort::Medium),
            fast_mode: true,
            mode: SessionMode::AcceptEdits,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
        };
        store.upsert_agent(&ag, None).expect("upsert agent");
        let loaded = store.get_agent("ag_fast").expect("get").expect("some");
        assert!(loaded.fast_mode);

        store
            .update_agent_fields(
                "ag_fast",
                None,
                None,
                None,
                None,
                None,
                None,
                None,
                Some(false),
            )
            .expect("disable fast");
        let disabled = store.get_agent("ag_fast").expect("get").expect("some");
        assert!(!disabled.fast_mode);

        // Replica persistence
        store
            .upsert_replica_agents("h_fast", std::slice::from_ref(&ag))
            .expect("upsert replica batch");
        let rep1 = store.list_replica_agents("h_fast").expect("list replica");
        assert_eq!(rep1.len(), 1);
        assert!(rep1[0].fast_mode);

        let mut ag_off = ag.clone();
        ag_off.fast_mode = false;
        store
            .upsert_single_replica_agent("h_fast", &ag_off)
            .expect("upsert single replica");
        let rep2 = store.list_replica_agents("h_fast").expect("list replica 2");
        assert_eq!(rep2.len(), 1);
        assert!(!rep2[0].fast_mode);

        // Profile persistence
        let prof = orbit_protocol::AgentProfile {
            profile_id: "prof_fast".into(),
            name: "Fast Coder".into(),
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            model: Some("claude-opus-4-6".into()),
            effort: Some(ReasoningEffort::High),
            fast_mode: true,
            mode: SessionMode::AcceptEdits,
            when_to_use: "Rapid iteration".into(),
            system_prompt_append: None,
            mcp_policy: orbit_protocol::McpToolPolicy::default(),
            created_at: now,
            updated_at: now,
        };
        store.upsert_profile(&prof).expect("upsert prof");
        let loaded_prof = store
            .get_profile("prof_fast")
            .expect("get prof")
            .expect("some prof");
        assert!(loaded_prof.fast_mode);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn update_agent_fields_preserves_unrelated_runtime_columns() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("time")
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "orbit_atomic_update_test_{}_{}",
            std::process::id(),
            nanos
        ));
        std::fs::create_dir_all(&dir).expect("create temp dir");
        let db_path = dir.join("orbit.sqlite");
        let store = OrbitStore::open(&db_path).expect("open store");

        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_atomic".into(),
                title: "Atomic".into(),
                cwd: "/repo".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");

        let mut labels = HashMap::new();
        labels.insert("env".into(), "prod".into());
        let ag = AgentSummary {
            agent_id: "ag_atomic".into(),
            workspace_id: "ws_atomic".into(),
            cwd: "/repo".into(),
            title: "Original Title".into(),
            provider: ProviderKind::ClaudeCode,
            model: Some("claude-opus-4-6".into()),
            effort: Some(ReasoningEffort::High),
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status: AgentStatus::Running {
                turn_id: "turn_active".into(),
            },
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 9,
            timeline_epoch: 2,
            created_at: now,
            updated_at: now,
            archived_at: Some(now),
            background: false,
            auto_archive: false,
            profile_id: Some("prof_1".into()),
            labels,
            attention: AttentionState::Permission,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 5,
            is_pinned: true,
            pinned_order: 7,
            handle: Some("lead".into()),
            cluster_suggestion: None,
            task_summary: Some("Working".into()),
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
        };
        store
            .upsert_agent(&ag, Some("native_sess_atomic"))
            .expect("upsert agent");

        // Targeted update changing ONLY fast_mode must leave all other runtime columns intact
        store
            .update_agent_fields(
                "ag_atomic",
                None,
                None,
                None,
                None,
                None,
                None,
                None,
                Some(true),
            )
            .expect("targeted fast_mode update");

        let updated = store
            .get_agent("ag_atomic")
            .expect("get")
            .expect("agent exists");
        assert!(updated.fast_mode);
        assert_eq!(updated.title, "Original Title");
        assert_eq!(
            updated.status,
            AgentStatus::Running {
                turn_id: "turn_active".into()
            }
        );
        assert_eq!(updated.attention, AttentionState::Permission);
        assert!(updated.is_pinned);
        assert_eq!(updated.pinned_order, 7);
        assert!(updated.archived_at.is_some());
        assert_eq!(updated.labels.get("env").map(String::as_str), Some("prod"));
        assert_eq!(updated.handle.as_deref(), Some("lead"));
        assert_eq!(updated.task_summary.as_deref(), Some("Working"));
        assert_eq!(
            store.get_persistence_ref("ag_atomic").expect("pref"),
            Some("native_sess_atomic".to_string())
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn acp_agent_id_roundtrip_agents_replica_and_profiles() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_acp".into(),
                title: "ACP Workspace".into(),
                cwd: "/tmp/acp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");

        let acp_agent = AgentSummary {
            agent_id: "ag_acp_1".into(),
            workspace_id: "ws_acp".into(),
            cwd: "/tmp/acp".into(),
            title: "OpenCode ACP Session".into(),
            provider: ProviderKind::Acp,
            model: Some("default".into()),
            effort: None,
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: Some("opencode".into()),
            has_pending_async_work: false,
        };

        store
            .upsert_agent(&acp_agent, Some("acp_sess_1"))
            .expect("upsert acp agent");
        let loaded = store
            .get_agent("ag_acp_1")
            .expect("get acp agent")
            .expect("exists");
        assert_eq!(loaded.provider, ProviderKind::Acp);
        assert_eq!(loaded.acp_agent_id.as_deref(), Some("opencode"));

        // Verify client_replica_agents roundtrip (both batch and single upsert)
        store
            .upsert_replica_agents("host_1", std::slice::from_ref(&acp_agent))
            .expect("upsert replica batch");
        let replica_list = store.list_replica_agents("host_1").expect("list replica");
        assert_eq!(replica_list.len(), 1);
        assert_eq!(replica_list[0].provider, ProviderKind::Acp);
        assert_eq!(replica_list[0].acp_agent_id.as_deref(), Some("opencode"));

        let mut updated_replica = acp_agent.clone();
        updated_replica.acp_agent_id = Some("gemini-cli".into());
        store
            .upsert_single_replica_agent("host_1", &updated_replica)
            .expect("upsert single replica");
        let replica_list2 = store.list_replica_agents("host_1").expect("list replica 2");
        assert_eq!(replica_list2[0].acp_agent_id.as_deref(), Some("gemini-cli"));

        // Verify switch_agent_provider updates acp_agent_id cleanly
        store
            .switch_agent_provider(
                "ag_acp_1",
                ProviderKind::Acp,
                None,
                None,
                false,
                Some("goose"),
            )
            .expect("switch to goose");
        let switched = store
            .get_agent("ag_acp_1")
            .expect("get switched")
            .expect("exists");
        assert_eq!(switched.acp_agent_id.as_deref(), Some("goose"));

        // Verify AgentProfile acp_agent_id roundtrip
        let profile = orbit_protocol::AgentProfile {
            profile_id: "prof_acp".into(),
            name: "OpenCode Worker".into(),
            provider: ProviderKind::Acp,
            acp_agent_id: Some("opencode".into()),
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            when_to_use: "Use for OpenCode ACP tasks".into(),
            system_prompt_append: None,
            mcp_policy: orbit_protocol::McpToolPolicy::default(),
            created_at: now,
            updated_at: now,
        };
        store.upsert_profile(&profile).expect("upsert acp profile");
        let loaded_prof = store
            .get_profile("prof_acp")
            .expect("get profile")
            .expect("exists");
        assert_eq!(loaded_prof.provider, ProviderKind::Acp);
        assert_eq!(loaded_prof.acp_agent_id.as_deref(), Some("opencode"));

        // Ensure PRAGMA user_version remains untouched (v6 from FTS5) and ensure_table_column is idempotent
        let conn = store.conn.lock().expect("lock");
        let ver_before: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("user_version");
        assert_eq!(ver_before, 6);
        ensure_table_column(&conn, "agents", "acp_agent_id", "TEXT").expect("idempotent 1");
        ensure_table_column(&conn, "client_replica_agents", "acp_agent_id", "TEXT")
            .expect("idempotent 2");
        let ver_after: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("user_version");
        assert_eq!(ver_after, ver_before);
    }

    #[test]
    fn provider_subagent_events_dedupe_historical_replay_and_coalesce_thinking_heartbeats() {
        let store = OrbitStore::open_in_memory().expect("open");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_sub_dedupe".into(),
                title: "Dedupe".into(),
                cwd: "/tmp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_parent_dedupe".into(),
                    workspace_id: "ws_sub_dedupe".into(),
                    cwd: "/tmp".into(),
                    title: "Parent".into(),
                    provider: ProviderKind::Antigravity,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::AcceptEdits,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    parent_host_id: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: None,
                    last_human_prompt_at: None,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    queued_prompts: Vec::new(),
                },
                None,
            )
            .expect("agent");

        assert!(
            !store
                .has_provider_subagent_events("ag_parent_dedupe", "sub_1")
                .expect("empty check")
        );

        // 1. Streaming thinking heartbeats for the same `wake_th_5` keep row count O(1) and
        //    preserve chronological `seq` while advancing `updated_seq` so reconnecting clients
        //    with `since_seq = ev1.seq` still observe updates in their original timeline slot.
        let (ev1, m1) = store
            .append_provider_subagent_event_upsert(
                "ag_parent_dedupe",
                "sub_1",
                TimelinePayload::AssistantThinking {
                    item_id: "wake_th_5".into(),
                    text: "Analyzing step 1...".into(),
                },
            )
            .expect("hb1");
        assert!(m1);
        let (ev2, m2) = store
            .append_provider_subagent_event_upsert(
                "ag_parent_dedupe",
                "sub_1",
                TimelinePayload::AssistantThinking {
                    item_id: "wake_th_5".into(),
                    text: "Analyzing step 1... and step 2".into(),
                },
            )
            .expect("hb2");
        assert!(m2);
        assert_eq!(
            ev2.seq, ev1.seq,
            "mutated thinking heartbeat must update in place keeping original seq"
        );
        assert_eq!(
            store
                .provider_subagent_event_count("ag_parent_dedupe", "sub_1")
                .expect("count after mutated thinking"),
            1
        );
        // Client catching up with `since_seq = ev1.seq` MUST observe the mutated thinking event!
        let (caught_up, _) = store
            .fetch_provider_subagent_events_since("ag_parent_dedupe", "sub_1", ev1.seq, 50)
            .expect("catchup after mutation");
        assert_eq!(caught_up.len(), 1);
        assert_eq!(caught_up[0].seq, ev1.seq);
        assert!(matches!(
            &caught_up[0].payload,
            TimelinePayload::AssistantThinking { text, .. } if text.contains("step 2")
        ));

        let (ev3, m3) = store
            .append_provider_subagent_event_upsert(
                "ag_parent_dedupe",
                "sub_1",
                TimelinePayload::AssistantThinking {
                    item_id: "wake_th_5".into(),
                    text: "Analyzing step 1... and step 2".into(),
                },
            )
            .expect("hb3 identical");
        assert!(!m3, "identical heartbeat must be a zero-write no-op");
        assert_eq!(ev3.seq, ev2.seq);

        // 2. Tool call transition (Running -> Completed) keeps O(1) row and original `seq` before reply
        let (tool_run, m_tr) = store
            .append_provider_subagent_event_upsert(
                "ag_parent_dedupe",
                "sub_1",
                TimelinePayload::ToolCall {
                    call_id: "wake_tool_5_0".into(),
                    status: ToolCallStatus::Running,
                    detail: ToolCallDetail::FileRead {
                        path: "src/lib.rs".into(),
                        start_line: None,
                        end_line: None,
                    },
                    background_task: None,
                },
            )
            .expect("tool run");
        assert!(m_tr);
        let msg_payload = TimelinePayload::AssistantMessage {
            item_id: "wake_msg_5".into(),
            text: "Done!".into(),
            streaming: false,
        };
        let tool_payload = TimelinePayload::ToolCall {
            call_id: "wake_tool_5_0".into(),
            status: ToolCallStatus::Completed,
            detail: ToolCallDetail::FileRead {
                path: "src/lib.rs".into(),
                start_line: None,
                end_line: None,
            },
            background_task: None,
        };
        let (tool_done, m_tool) = store
            .append_provider_subagent_event_upsert(
                "ag_parent_dedupe",
                "sub_1",
                tool_payload.clone(),
            )
            .expect("tool");
        let (msg_ev, m_msg) = store
            .append_provider_subagent_event_upsert("ag_parent_dedupe", "sub_1", msg_payload.clone())
            .expect("msg");
        assert!(m_msg && m_tool);
        assert_eq!(
            tool_done.seq, tool_run.seq,
            "completing a subagent tool call must preserve its chronological seq"
        );
        assert!(
            tool_done.seq < msg_ev.seq,
            "completed tool card must stay above assistant reply"
        );
        assert_eq!(
            store
                .provider_subagent_event_count("ag_parent_dedupe", "sub_1")
                .expect("count"),
            3
        );

        // Replaying a stale `Running` update for an already-completed tool call must be ignored.
        let (downgrade_ev, downgrade_mut) = store
            .append_provider_subagent_event_upsert(
                "ag_parent_dedupe",
                "sub_1",
                TimelinePayload::ToolCall {
                    call_id: "wake_tool_5_0".into(),
                    status: ToolCallStatus::Running,
                    detail: ToolCallDetail::FileRead {
                        path: "src/lib.rs".into(),
                        start_line: None,
                        end_line: None,
                    },
                    background_task: None,
                },
            )
            .expect("stale running downgrade replay");
        assert!(
            !downgrade_mut,
            "terminal subagent tool call must not downgrade back to Running"
        );
        assert!(matches!(
            downgrade_ev.payload,
            TimelinePayload::ToolCall {
                status: ToolCallStatus::Completed,
                ..
            }
        ));

        // Replay the entire historical sequence twice (simulating 2 daemon restarts)
        for _ in 0..2 {
            let (_, rm1) = store
                .append_provider_subagent_event_upsert(
                    "ag_parent_dedupe",
                    "sub_1",
                    TimelinePayload::AssistantThinking {
                        item_id: "wake_th_5".into(),
                        text: "Analyzing step 1... and step 2".into(),
                    },
                )
                .expect("replay th");
            let (_, rm2) = store
                .append_provider_subagent_event_upsert(
                    "ag_parent_dedupe",
                    "sub_1",
                    msg_payload.clone(),
                )
                .expect("replay msg");
            let (_, rm3) = store
                .append_provider_subagent_event_upsert(
                    "ag_parent_dedupe",
                    "sub_1",
                    tool_payload.clone(),
                )
                .expect("replay tool");
            assert!(
                !rm1 && !rm2 && !rm3,
                "historical replay must not mutate or duplicate"
            );
        }
        assert_eq!(
            store
                .provider_subagent_event_count("ag_parent_dedupe", "sub_1")
                .expect("count after replay"),
            3
        );
        let (ordered, _) = store
            .fetch_provider_subagent_events_since("ag_parent_dedupe", "sub_1", 0, 50)
            .expect("ordered fetch");
        assert_eq!(ordered.len(), 3);
        assert!(matches!(
            ordered[0].payload,
            TimelinePayload::AssistantThinking { .. }
        ));
        assert!(matches!(
            ordered[1].payload,
            TimelinePayload::ToolCall {
                status: ToolCallStatus::Completed,
                ..
            }
        ));
        assert!(matches!(
            ordered[2].payload,
            TimelinePayload::AssistantMessage { .. }
        ));
        assert!(
            store
                .has_provider_subagent_events("ag_parent_dedupe", "sub_1")
                .expect("has events")
        );

        // 3. Main timeline `AssistantThinking` heartbeats advance seq on mutation (1 row) and no-op on identical
        let (t1, tm1) = store
            .append_timeline_event_deduped(
                "ag_parent_dedupe",
                1,
                None,
                TimelinePayload::AssistantThinking {
                    item_id: "wake_th_main_9".into(),
                    text: "Thinking part A".into(),
                },
            )
            .expect("main th1");
        assert!(tm1);
        let (t1_dup, tm1_dup) = store
            .append_timeline_event_deduped(
                "ag_parent_dedupe",
                1,
                None,
                TimelinePayload::AssistantThinking {
                    item_id: "wake_th_main_9".into(),
                    text: "Thinking part A".into(),
                },
            )
            .expect("main th1 dup");
        assert!(!tm1_dup);
        assert_eq!(t1_dup.seq, t1.seq);
        let (t2, tm2) = store
            .append_timeline_event_deduped(
                "ag_parent_dedupe",
                1,
                None,
                TimelinePayload::AssistantThinking {
                    item_id: "wake_th_main_9".into(),
                    text: "Thinking part A + B".into(),
                },
            )
            .expect("main th2");
        assert!(tm2);
        assert!(
            t2.seq > t1.seq,
            "mutated main timeline thinking must advance seq past since_seq"
        );
        let (rows, _) = store
            .fetch_timeline_since("ag_parent_dedupe", 0, 50)
            .expect("fetch main");
        assert_eq!(rows.len(), 1);
        assert!(matches!(
            &rows[0].payload,
            TimelinePayload::AssistantThinking { item_id, text }
                if item_id == "wake_th_main_9" && text == "Thinking part A + B"
        ));

        // 4. `upsert_provider_subagent` preserves existing real title when post-restart fallback passes title == subagent_id
        store
            .upsert_provider_subagent(&orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "sub_title_keep".into(),
                parent_agent_id: "ag_parent_dedupe".into(),
                parent_subagent_id: None,
                title: "Database Migration Engineer".into(),
                subtitle: None,
                model: Some("claude-opus-4-6".into()),
                status: orbit_protocol::ProviderSubagentStatus::Running,
                created_at: now,
                updated_at: now,
            })
            .expect("upsert real title");
        store
            .upsert_provider_subagent(&orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "sub_title_keep".into(),
                parent_agent_id: "ag_parent_dedupe".into(),
                parent_subagent_id: None,
                title: "sub_title_keep".into(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Completed,
                created_at: now,
                updated_at: now,
            })
            .expect("upsert synthetic id title");
        let listed = store
            .list_provider_subagents("ag_parent_dedupe")
            .expect("list subagents");
        let kept = listed
            .iter()
            .find(|s| s.subagent_id == "sub_title_keep")
            .expect("found");
        assert_eq!(kept.title, "Database Migration Engineer");
        assert_eq!(kept.model.as_deref(), Some("claude-opus-4-6"));
        assert_eq!(
            kept.status,
            orbit_protocol::ProviderSubagentStatus::Completed
        );

        // Ensure PRAGMA user_version remains 6
        let conn = store.conn.lock().expect("lock");
        let ver: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("user_version");
        assert_eq!(ver, 6);
    }

    #[test]
    fn latest_assistant_message_reads_newest_past_500_events() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_long".into(),
                title: "Long".into(),
                cwd: "/tmp/long".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_long".into(),
                    workspace_id: "ws_long".into(),
                    cwd: "/tmp/long".into(),
                    title: "Long Turn".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::AcceptEdits,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                None,
            )
            .expect("upsert agent");

        // Append an early assistant message, then 550 tool calls, then the final assistant message.
        store
            .append_timeline_event(
                "ag_long",
                1,
                None,
                TimelinePayload::AssistantMessage {
                    item_id: "m_early".into(),
                    text: "Early message".into(),
                    streaming: false,
                },
            )
            .expect("early msg");
        for i in 0..550 {
            store
                .append_timeline_event(
                    "ag_long",
                    1,
                    None,
                    TimelinePayload::ToolCall {
                        call_id: format!("c_{i}"),
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::FileRead {
                            path: format!("src/f{i}.rs"),
                            start_line: Some(1),
                            end_line: Some(10),
                        },
                        background_task: None,
                    },
                )
                .expect("tool event");
        }
        store
            .append_timeline_event(
                "ag_long",
                1,
                None,
                TimelinePayload::AssistantMessage {
                    item_id: "m_final".into(),
                    text: "Final summary past 500 events".into(),
                    streaming: false,
                },
            )
            .expect("final msg");

        let latest = store
            .latest_assistant_message("ag_long")
            .expect("query latest assistant message");
        assert_eq!(latest.as_deref(), Some("Final summary past 500 events"));
    }

    #[test]
    fn client_and_connected_hosts_persist_pairing_secret_and_migrate_legacy_dbs() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_store_pairing_mig_{}.db",
            uuid::Uuid::new_v4()
        ));

        // Simulate a pre-auth database lacking `pairing_secret` columns
        {
            let raw = Connection::open(&tmp).expect("open raw db");
            raw.execute_batch(
                "
                CREATE TABLE client_hosts (
                    host_id               TEXT PRIMARY KEY,
                    display_name          TEXT NOT NULL,
                    daemon_pubkey_b64     TEXT NOT NULL,
                    direct_endpoints_json TEXT NOT NULL,
                    relay_url             TEXT,
                    meta_json             TEXT,
                    updated_at            TEXT NOT NULL
                );
                INSERT INTO client_hosts (
                    host_id, display_name, daemon_pubkey_b64, direct_endpoints_json, relay_url, meta_json, updated_at
                ) VALUES ('host_legacy', 'legacy-box', 'pk_legacy', '[]', NULL, NULL, '2026-01-01T00:00:00Z');

                CREATE TABLE connected_hosts (
                    registration_id       TEXT PRIMARY KEY,
                    host_id               TEXT,
                    label                 TEXT NOT NULL,
                    daemon_pubkey_b64     TEXT NOT NULL,
                    direct_endpoints_json TEXT NOT NULL DEFAULT '[]',
                    relay_url             TEXT,
                    enabled               INTEGER NOT NULL DEFAULT 1,
                    created_at            TEXT NOT NULL,
                    updated_at            TEXT NOT NULL
                );
                INSERT INTO connected_hosts (
                    registration_id, host_id, label, daemon_pubkey_b64, direct_endpoints_json, relay_url, enabled, created_at, updated_at
                ) VALUES ('ch_legacy', 'host_peer_legacy', 'peer', 'pk_peer', '[]', NULL, 1, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z');
                ",
            )
            .expect("seed legacy schema");
        }

        // Opening through `OrbitStore::open` must migrate cleanly without data loss
        let store = OrbitStore::open(&tmp).expect("migrate legacy db");
        let legacy_clients = store.list_client_hosts().expect("list legacy clients");
        assert_eq!(legacy_clients.len(), 1);
        assert_eq!(legacy_clients[0].host_id, "host_legacy");
        assert_eq!(legacy_clients[0].pairing_secret, "");
        assert!(legacy_clients[0].mesh_participate);

        let legacy_connected = store.list_connected_hosts().expect("list legacy connected");
        assert_eq!(legacy_connected.len(), 1);
        assert_eq!(legacy_connected[0].registration_id, "ch_legacy");
        assert_eq!(legacy_connected[0].mesh_id, DEFAULT_MESH_ID);
        assert_eq!(legacy_connected[0].pairing_secret, "");

        // Upserting with a real secret persists and updates it directly
        let mut updated = legacy_clients[0].clone();
        updated.pairing_secret = "persisted-secret-value-0123456789abcdef0123".into();
        updated.mesh_participate = false;
        updated.meta.pairing_secret_updated_at_ms = 12345;
        store.upsert_client_host(&updated).expect("upsert secret");
        let loaded = &store.list_client_hosts().expect("list")[0];
        assert_eq!(
            loaded.pairing_secret,
            "persisted-secret-value-0123456789abcdef0123"
        );
        assert!(!loaded.mesh_participate);
        assert_eq!(loaded.meta.pairing_secret_updated_at_ms, 12345);
        updated.pairing_secret = "rotated-secret-value-9876543210fedcba98765".into();
        store.upsert_client_host(&updated).expect("rotate secret");
        assert_eq!(
            store.list_client_hosts().expect("list")[0].pairing_secret,
            "rotated-secret-value-9876543210fedcba98765"
        );

        let mut peer = legacy_connected[0].clone();
        peer.pairing_secret = "peer-secret-value-0123456789abcdef01234567".into();
        store
            .upsert_connected_host(&peer)
            .expect("upsert connected secret");
        assert_eq!(
            store
                .get_connected_host("ch_legacy")
                .expect("get")
                .expect("some")
                .pairing_secret,
            "peer-secret-value-0123456789abcdef01234567"
        );

        let _ = std::fs::remove_file(&tmp);
    }

    #[cfg(unix)]
    #[test]
    fn sqlite_open_enforces_0600_permissions_on_db_and_sidecars() {
        use std::os::unix::fs::PermissionsExt;

        let base = std::env::temp_dir().join(format!("orbit_store_perm_{}", uuid::Uuid::new_v4()));
        let orbit_dir = base.join(".orbit");
        std::fs::create_dir_all(&orbit_dir).expect("mkdir .orbit");
        std::fs::set_permissions(&orbit_dir, std::fs::Permissions::from_mode(0o755))
            .expect("set 0755");
        let db_path = orbit_dir.join("desktop-client.sqlite");

        // 1. Fresh DB is born 0600 and `.orbit` parent dir is hardened to 0700
        let store = OrbitStore::open(&db_path).expect("open fresh store");
        let dir_mode = std::fs::metadata(&orbit_dir)
            .expect("dir meta")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(dir_mode, 0o700);
        let db_mode = std::fs::metadata(&db_path)
            .expect("db meta")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(db_mode, 0o600);
        drop(store);

        // 2. Pre-existing lax permissions (0644) on DB and `-wal` / `-shm` sidecars are hardened to 0600 on reopen
        let mut wal_os = db_path.as_os_str().to_os_string();
        wal_os.push("-wal");
        let wal_path = std::path::PathBuf::from(wal_os);
        let mut shm_os = db_path.as_os_str().to_os_string();
        shm_os.push("-shm");
        let shm_path = std::path::PathBuf::from(shm_os);
        std::fs::write(&wal_path, b"").expect("touch wal");
        std::fs::write(&shm_path, b"").expect("touch shm");
        for p in [&db_path, &wal_path, &shm_path] {
            std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o644)).expect("set 0644");
        }

        let _reopened = OrbitStore::open(&db_path).expect("reopen store");
        for p in [&db_path, &wal_path, &shm_path] {
            if p.exists() {
                let mode = std::fs::metadata(p).expect("meta").permissions().mode() & 0o777;
                assert_eq!(mode, 0o600, "expected 0600 on {}", p.display());
            }
        }

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn late_assistant_finalization_after_user_prompt_updates_pre_prompt_row_in_place() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();

        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_late_fin".into(),
                title: "orbit".into(),
                cwd: "/workspace/orbit".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");

        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_late_fin".into(),
                    workspace_id: "ws_late_fin".into(),
                    cwd: "/workspace/orbit".into(),
                    title: "Late Finalization Agent".into(),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::AcceptEdits,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                None,
            )
            .expect("upsert agent");

        // Turn 1: prompt + streaming assistant reply
        let p1 = store
            .append_timeline_event(
                "ag_late_fin",
                1,
                Some("turn_1"),
                TimelinePayload::UserPrompt {
                    message_id: "u1".into(),
                    text: "First question".into(),
                    badges: Vec::new(),
                },
            )
            .expect("p1");
        let a1_stream = store
            .append_timeline_event(
                "ag_late_fin",
                1,
                Some("turn_1"),
                TimelinePayload::AssistantMessage {
                    item_id: "agy_msg_turn_1_1".into(),
                    text: "DraftAnswerTokenBeforePrompt".into(),
                    streaming: true,
                },
            )
            .expect("a1 stream");

        // Turn 2 prompt lands BEFORE Turn 1's `streaming: false` finalization arrives
        let p2 = store
            .append_timeline_event(
                "ag_late_fin",
                1,
                Some("turn_2"),
                TimelinePayload::UserPrompt {
                    message_id: "u2".into(),
                    text: "Second question".into(),
                    badges: Vec::new(),
                },
            )
            .expect("p2");

        // Late finalization for Turn 1's `item_id` arrives AFTER `p2`
        let (a1_final, mutated) = store
            .append_timeline_event_deduped(
                "ag_late_fin",
                1,
                Some("turn_1"),
                TimelinePayload::AssistantMessage {
                    item_id: "agy_msg_turn_1_1".into(),
                    text: "FinalAnswerTokenUnique99".into(),
                    streaming: false,
                },
            )
            .expect("late final");
        assert!(mutated);
        assert_eq!(
            a1_final.seq, a1_stream.seq,
            "late finalization MUST update original pre-prompt row in place"
        );

        let ag = store
            .get_agent("ag_late_fin")
            .expect("get agent")
            .expect("agent exists");
        assert_eq!(
            ag.timeline_epoch, 1,
            "in-place update must bump timeline_epoch"
        );
        assert_eq!(
            ag.latest_seq, p2.seq,
            "latest_seq must stay at p2 without inserting a duplicate row after p2"
        );

        let (events, _) = store
            .fetch_timeline_since("ag_late_fin", 0, 50)
            .expect("fetch timeline");
        assert_eq!(
            events.len(),
            3,
            "timeline must contain exactly [p1, a1_final, p2] with zero duplicate after p2"
        );
        assert_eq!(events[0].seq, p1.seq);
        assert_eq!(events[1].seq, a1_stream.seq);
        assert_eq!(events[2].seq, p2.seq);
        assert!(matches!(
            &events[1].payload,
            TimelinePayload::AssistantMessage {
                item_id,
                text,
                streaming: false,
            } if item_id == "agy_msg_turn_1_1" && text == "FinalAnswerTokenUnique99"
        ));

        // FTS5 index reflects the finalized text at the original pre-prompt seq
        let hits = store
            .search_daemon_messages("FinalAnswerTokenUnique99", 10)
            .expect("fts search");
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].seq, a1_stream.seq);

        // Re-sending the exact same finalized payload is a no-op (`mutated == false`) and does not duplicate
        let (a1_dup, mutated_dup) = store
            .append_timeline_event_deduped(
                "ag_late_fin",
                1,
                Some("turn_1"),
                TimelinePayload::AssistantMessage {
                    item_id: "agy_msg_turn_1_1".into(),
                    text: "FinalAnswerTokenUnique99".into(),
                    streaming: false,
                },
            )
            .expect("dup final");
        assert!(!mutated_dup);
        assert_eq!(a1_dup.seq, a1_stream.seq);
        let (events_after_dup, _) = store
            .fetch_timeline_since("ag_late_fin", 0, 50)
            .expect("fetch timeline after dup");
        assert_eq!(events_after_dup.len(), 3);

        // Turn-scoped protection: a DIFFERENT turn reusing the same `item_id` MUST NOT overwrite
        // Turn 1's reply — it inserts a fresh row after `p2` instead!
        let (a2_same_id, mutated_t2) = store
            .append_timeline_event_deduped(
                "ag_late_fin",
                1,
                Some("turn_2"),
                TimelinePayload::AssistantMessage {
                    item_id: "agy_msg_turn_1_1".into(),
                    text: "TurnTwoDistinctAnswer".into(),
                    streaming: false,
                },
            )
            .expect("turn 2 reused item_id");
        assert!(mutated_t2);
        assert!(
            a2_same_id.seq > p2.seq,
            "different turn_id must append after p2 and never clobber turn_1's row"
        );
        let (events_t2, _) = store
            .fetch_timeline_since("ag_late_fin", 0, 50)
            .expect("fetch timeline t2");
        assert_eq!(events_t2.len(), 4);
        assert!(matches!(
            &events_t2[1].payload,
            TimelinePayload::AssistantMessage { text, .. } if text == "FinalAnswerTokenUnique99"
        ));
        assert!(matches!(
            &events_t2[3].payload,
            TimelinePayload::AssistantMessage { text, .. } if text == "TurnTwoDistinctAnswer"
        ));

        // Legacy shared item IDs (e.g. `agy_msg_default`) never coalesce back across turn boundaries
        let legacy_1 = store
            .append_timeline_event(
                "ag_late_fin",
                1,
                None,
                TimelinePayload::AssistantMessage {
                    item_id: "agy_msg_default".into(),
                    text: "Legacy turn 2".into(),
                    streaming: false,
                },
            )
            .expect("legacy 1");
        let p3 = store
            .append_timeline_event(
                "ag_late_fin",
                1,
                Some("turn_3"),
                TimelinePayload::UserPrompt {
                    message_id: "u3".into(),
                    text: "Third question".into(),
                    badges: Vec::new(),
                },
            )
            .expect("p3");
        let (legacy_2, _) = store
            .append_timeline_event_deduped(
                "ag_late_fin",
                1,
                None,
                TimelinePayload::AssistantMessage {
                    item_id: "agy_msg_default".into(),
                    text: "Legacy turn 3".into(),
                    streaming: false,
                },
            )
            .expect("legacy 2");
        assert!(
            legacy_2.seq > p3.seq && legacy_2.seq != legacy_1.seq,
            "legacy shared item_id must never overwrite a pre-boundary row"
        );
    }

    fn store_with_tail_agent() -> OrbitStore {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "ws".into(),
                cwd: "/tmp/tail".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_tail".into(),
                    workspace_id: "ws_1".into(),
                    cwd: "/tmp/tail".into(),
                    title: "Tail".into(),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                None,
            )
            .expect("upsert");

        store
    }

    #[test]
    fn outline_query_reads_only_this_agents_prompts_across_pages() {
        let store = store_with_tail_agent();
        let mut other = store
            .get_agent("ag_tail")
            .expect("read")
            .expect("seed agent");
        other.agent_id = "other".into();
        store.upsert_agent(&other, None).expect("second agent");
        let append = |agent: &str, text: &str, badges| {
            store
                .append_timeline_event(
                    agent,
                    0,
                    None,
                    TimelinePayload::UserPrompt {
                        message_id: text.into(),
                        text: text.into(),
                        badges,
                    },
                )
                .expect("append prompt")
                .seq
        };
        let first = append(
            "ag_tail",
            "<orbit-context>hidden</orbit-context> first\n prompt",
            vec![],
        );
        append("other", "different agent", vec![]);
        append(
            "ag_tail",
            "",
            vec![PromptBadge {
                kind: "slash".into(),
                label: "/compact".into(),
                path: None,
            }],
        );
        let last = append("ag_tail", "last", vec![]);
        store
            .append_timeline_event(
                "ag_tail",
                0,
                None,
                TimelinePayload::AssistantMessage {
                    item_id: "reply".into(),
                    text: "tail".into(),
                    streaming: false,
                },
            )
            .expect("append reply");
        assert!(
            store
                .fetch_timeline_tail_budgeted("ag_tail", 1, usize::MAX)
                .expect("tail")
                .1
        );
        assert_eq!(
            store
                .fetch_timeline_outline_prompts("ag_tail")
                .expect("outline"),
            vec![
                TimelineOutlinePrompt {
                    seq: first,
                    preview: "first prompt".into()
                },
                TimelineOutlinePrompt {
                    seq: last,
                    preview: "last".into()
                },
            ]
        );

        let all_events = store
            .fetch_timeline_since("ag_tail", 0, 100)
            .expect("all")
            .0;
        store
            .upsert_replica_timeline_events_batch_for_host("host_1", &all_events)
            .expect("replica upsert");
        let (rep_tail, rep_has_older) = store
            .fetch_replica_timeline_tail("ag_tail", 1)
            .expect("replica tail");
        assert_eq!(rep_tail.len(), 1);
        assert!(rep_has_older);
        assert_eq!(
            store
                .fetch_replica_outline_prompts("ag_tail")
                .expect("replica outline"),
            vec![
                TimelineOutlinePrompt {
                    seq: first,
                    preview: "first prompt".into()
                },
                TimelineOutlinePrompt {
                    seq: last,
                    preview: "last".into()
                },
            ]
        );
    }

    #[test]
    fn tail_and_before_timeline_pagination_respect_limits_and_ascending_order() {
        let store = store_with_tail_agent();
        let mut seqs = Vec::new();
        for i in 1..=5 {
            let ev = store
                .append_timeline_event(
                    "ag_tail",
                    0,
                    None,
                    TimelinePayload::AssistantMessage {
                        item_id: format!("m{i}"),
                        text: format!("msg-{i}-{}", "x".repeat(400)),
                        streaming: false,
                    },
                )
                .expect("append");
            seqs.push(ev.seq);
        }

        // Tail count cap returns newest 2 events in ascending order + has_older=true
        let (tail, has_older) = store
            .fetch_timeline_tail_budgeted("ag_tail", 2, usize::MAX)
            .expect("tail");
        assert!(has_older);
        assert_eq!(
            tail.iter().map(|e| e.seq).collect::<Vec<_>>(),
            vec![seqs[3], seqs[4]]
        );

        // Backward page before tail[0] yields the next 2 older events in ascending order
        let (older1, more1) = store
            .fetch_timeline_before_budgeted("ag_tail", tail[0].seq, 2, usize::MAX)
            .expect("before 1");
        assert!(more1);
        assert_eq!(
            older1.iter().map(|e| e.seq).collect::<Vec<_>>(),
            vec![seqs[1], seqs[2]]
        );

        // Final backward page reaches seq[0] with has_more_older=false
        let (older2, more2) = store
            .fetch_timeline_before_budgeted("ag_tail", older1[0].seq, 10, usize::MAX)
            .expect("before 2");
        assert!(!more2);
        assert_eq!(
            older2.iter().map(|e| e.seq).collect::<Vec<_>>(),
            vec![seqs[0]]
        );

        // Replica tail & before work symmetrically
        let mut all_evs = older2;
        all_evs.extend(older1);
        all_evs.extend(tail);
        store
            .upsert_replica_timeline_events_batch(&all_evs)
            .expect("seed replica");

        let (rep_tail, rep_has_older) = store
            .fetch_replica_timeline_tail("ag_tail", 2)
            .expect("rep tail");
        assert!(rep_has_older);
        assert_eq!(
            rep_tail.iter().map(|e| e.seq).collect::<Vec<_>>(),
            vec![seqs[3], seqs[4]]
        );
        assert!(
            store
                .has_replica_timeline_before("ag_tail", rep_tail[0].seq)
                .expect("has before")
        );
        let (rep_before, rep_more) = store
            .fetch_replica_timeline_before("ag_tail", rep_tail[0].seq, 10)
            .expect("rep before");
        assert!(!rep_more);
        assert_eq!(
            rep_before.iter().map(|e| e.seq).collect::<Vec<_>>(),
            vec![seqs[0], seqs[1], seqs[2]]
        );
    }

    #[test]
    fn agent_message_delivery_updates_patch_original_row_preserving_seq() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "ws".into(),
                cwd: "/tmp/w".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_deliv".into(),
                    workspace_id: "ws_1".into(),
                    cwd: "/tmp/w".into(),
                    title: "Parent".into(),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    mode: SessionMode::AcceptEdits,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    queued_prompts: vec![],
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                },
                None,
            )
            .expect("upsert agent");

        let ev_msg = store
            .append_timeline_event(
                "ag_deliv",
                1,
                Some("turn_fin"),
                TimelinePayload::AgentMessage {
                    message_id: "fin_42".into(),
                    kind: orbit_protocol::AgentMessageKind::FinishNotification,
                    source_agent_id: Some("ag_child".into()),
                    source_host_id: None,
                    source_title: Some("Child".into()),
                    event: Some("finished".into()),
                    text: "Child completed".into(),
                    permission_context: None,
                    delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Queued),
                    delivery_turn_id: Some("turn_fin".into()),
                    blocking_turn_id: Some("turn_active".into()),
                    queued_at_ms: Some(1_000),
                    dispatched_at_ms: None,
                    settled_at_ms: None,
                },
            )
            .expect("append AgentMessage");

        let ev_reply = store
            .append_timeline_event(
                "ag_deliv",
                1,
                Some("turn_active"),
                TimelinePayload::AssistantMessage {
                    item_id: "msg_1".into(),
                    text: "Parent active reply finished".into(),
                    streaming: false,
                },
            )
            .expect("append AssistantMessage");

        let ev_disp = store
            .append_timeline_event(
                "ag_deliv",
                1,
                None,
                TimelinePayload::AgentMessageDeliveryUpdated {
                    message_id: "fin_42".into(),
                    status: orbit_protocol::AgentMessageDeliveryStatus::Dispatched,
                    delivery_turn_id: Some("turn_fin".into()),
                    blocking_turn_id: None,
                    timestamp_ms: 2_500,
                },
            )
            .expect("append Dispatched");

        let ev_settled = store
            .append_timeline_event(
                "ag_deliv",
                1,
                None,
                TimelinePayload::AgentMessageDeliveryUpdated {
                    message_id: "fin_42".into(),
                    status: orbit_protocol::AgentMessageDeliveryStatus::Settled,
                    delivery_turn_id: Some("turn_fin".into()),
                    blocking_turn_id: None,
                    timestamp_ms: 4_200,
                },
            )
            .expect("append Settled");

        assert!(ev_msg.seq < ev_reply.seq);
        assert!(ev_reply.seq < ev_disp.seq);
        assert!(ev_disp.seq < ev_settled.seq);

        let (events, _) = store
            .fetch_timeline_since("ag_deliv", 0, 50)
            .expect("fetch timeline");
        assert_eq!(events.len(), 4);
        assert_eq!(events[0].seq, ev_msg.seq);
        match &events[0].payload {
            TimelinePayload::AgentMessage {
                delivery_status,
                blocking_turn_id,
                queued_at_ms,
                dispatched_at_ms,
                settled_at_ms,
                ..
            } => {
                assert_eq!(
                    *delivery_status,
                    Some(orbit_protocol::AgentMessageDeliveryStatus::Settled)
                );
                assert!(blocking_turn_id.is_none());
                assert_eq!(*queued_at_ms, Some(1_000));
                assert_eq!(*dispatched_at_ms, Some(2_500));
                assert_eq!(*settled_at_ms, Some(4_200));
            }
            other => panic!("unexpected payload: {other:?}"),
        }

        // Verify replica table also patches in place on batch upsert
        store
            .upsert_replica_timeline_events_batch(&[
                ev_msg.clone(),
                ev_reply.clone(),
                ev_disp,
                ev_settled,
            ])
            .expect("upsert replica batch");
        let (rep_events, _) = store
            .fetch_replica_timeline_tail("ag_deliv", 10)
            .expect("fetch replica");
        match &rep_events[0].payload {
            TimelinePayload::AgentMessage {
                delivery_status,
                dispatched_at_ms,
                settled_at_ms,
                ..
            } => {
                assert_eq!(
                    *delivery_status,
                    Some(orbit_protocol::AgentMessageDeliveryStatus::Settled)
                );
                assert_eq!(*dispatched_at_ms, Some(2_500));
                assert_eq!(*settled_at_ms, Some(4_200));
            }
            other => panic!("unexpected replica payload: {other:?}"),
        }
    }

    #[test]
    fn restore_queued_prompt_preserves_original_sort_order_and_created_at() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_q".into(),
                title: "Queue WS".into(),
                cwd: "/tmp/ws_q".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_q".into(),
                    workspace_id: "ws_q".into(),
                    cwd: "/tmp/ws_q".into(),
                    title: "Queue Agent".into(),
                    provider: ProviderKind::Codex,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Auto,
                    status: AgentStatus::Running {
                        turn_id: "t1".into(),
                    },
                    parent_agent_id: None,
                    parent_host_id: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    queued_prompts: vec![],
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                },
                None,
            )
            .expect("upsert agent");

        let one = store
            .enqueue_agent_prompt("ag_q", "q_one", "wire one", "one", &[])
            .expect("enqueue one");
        let two = store
            .enqueue_agent_prompt("ag_q", "q_two", "wire two", "two", &[])
            .expect("enqueue two");
        let three = store
            .enqueue_agent_prompt("ag_q", "q_three", "wire three", "three", &[])
            .expect("enqueue three");

        // Taking head (`one`) and restoring it must return it to index 0 with original created_at.
        let taken_one = store
            .take_queued_prompt("ag_q", &one.queue_id)
            .expect("take one")
            .expect("one present");
        let restored_one = store
            .restore_queued_prompt("ag_q", &taken_one)
            .expect("restore one");
        assert_eq!(restored_one.created_at, one.created_at);
        let ids: Vec<String> = store
            .get_agent("ag_q")
            .expect("get agent")
            .expect("agent")
            .queued_prompts
            .into_iter()
            .map(|q| q.queue_id)
            .collect();
        assert_eq!(ids, vec!["q_one", "q_two", "q_three"]);

        // Taking middle (`two`) and restoring it must return it between `one` and `three`.
        let taken_two = store
            .take_queued_prompt("ag_q", &two.queue_id)
            .expect("take two")
            .expect("two present");
        let restored_two = store
            .restore_queued_prompt("ag_q", &taken_two)
            .expect("restore two");
        assert_eq!(restored_two.created_at, two.created_at);
        let ids_after_mid: Vec<String> = store
            .get_agent("ag_q")
            .expect("get agent")
            .expect("agent")
            .queued_prompts
            .into_iter()
            .map(|q| q.queue_id)
            .collect();
        assert_eq!(ids_after_mid, vec!["q_one", "q_two", "q_three"]);
        assert_eq!(three.queue_id, "q_three");

        // R3-04: Taking middle (`two`), reordering remaining to `[three, one]` (sort_order 1, 2),
        // then restoring `two` (sort_order 2) MUST shift colliding `sort_order`s so all sort_orders
        // remain strictly unique (1, 2, 3) and `two` restores at slot 2 (`[three, two, one]`)!
        let taken_two_again = store
            .take_queued_prompt("ag_q", &two.queue_id)
            .expect("take two again")
            .expect("two present");
        let reordered = store
            .reorder_queued_prompts("ag_q", &["q_three".into(), "q_one".into()])
            .expect("reorder remaining");
        assert!(reordered);
        let restored_after_reorder = store
            .restore_queued_prompt("ag_q", &taken_two_again)
            .expect("restore two after concurrent reorder");
        assert_eq!(restored_after_reorder.created_at, two.created_at);
        let ids_after_reorder: Vec<String> = store
            .get_agent("ag_q")
            .expect("get agent")
            .expect("agent")
            .queued_prompts
            .into_iter()
            .map(|q| q.queue_id)
            .collect();
        assert_eq!(ids_after_reorder, vec!["q_three", "q_two", "q_one"]);
        let s_three = store
            .peek_queued_prompt("ag_q", "q_three")
            .expect("peek three")
            .expect("three")
            .sort_order;
        let s_two = store
            .peek_queued_prompt("ag_q", "q_two")
            .expect("peek two")
            .expect("two")
            .sort_order;
        let s_one = store
            .peek_queued_prompt("ag_q", "q_one")
            .expect("peek one")
            .expect("one")
            .sort_order;
        assert_eq!((s_three, s_two, s_one), (1, 2, 3));

        // R3-04 / R4-04: `rollback_unbroadcast_user_prompt` removes unbroadcast UserPrompt,
        // FTS5 search index entry, checkpoint, and restores `latest_seq` and `read_seq`.
        let ev = store
            .append_timeline_event(
                "ag_q",
                1,
                Some("t_rb"),
                TimelinePayload::UserPrompt {
                    message_id: "u_q_rb".into(),
                    text: "rollback_unique_fts_token".into(),
                    badges: vec![],
                },
            )
            .expect("append prompt");
        assert_eq!(
            store
                .search_daemon_messages_scoped("rollback_unique_fts_token", Some("ag_q"), 10)
                .expect("fts before rollback")
                .len(),
            1
        );
        store
            .save_turn_checkpoint("ag_q", ev.seq, Some("t_rb"), "deadbeef")
            .expect("save cp");
        let _ = store.mark_agent_read_seq("ag_q", Some(ev.seq));
        store
            .rollback_unbroadcast_user_prompt("ag_q", ev.seq, 0, 0)
            .expect("rollback user prompt");
        let (evs_after_rb, _) = store
            .fetch_timeline_since("ag_q", 0, 10)
            .expect("fetch timeline");
        assert!(evs_after_rb.is_empty());
        assert!(
            store
                .search_daemon_messages_scoped("rollback_unique_fts_token", Some("ag_q"), 10)
                .expect("fts after rollback")
                .is_empty(),
            "rollback_unbroadcast_user_prompt must delete matching FTS5 row inside same tx (R4-04)"
        );
        assert!(
            store
                .get_turn_checkpoint("ag_q", ev.seq)
                .expect("get cp")
                .is_none()
        );
        let ag_rb = store.get_agent("ag_q").expect("get").expect("ag");
        assert_eq!(ag_rb.latest_seq, 0);
        assert_eq!(ag_rb.read_seq, 0);

        // R4-04: `commit_protective_queued_prompt_atomic` aborts cleanly when `on_before_commit`
        // returns Err, leaving 0 visible timeline rows, 0 FTS5 hits, 0 checkpoints, and exact
        // original queue order/timestamps; succeeding commits all mutations atomically.
        let abort_res: Result<ProtectiveQueueCommitOutcome, StoreError> = store
            .commit_protective_queued_prompt_atomic(
                ProtectiveQueueCommitRequest {
                    agent_id: "ag_q",
                    queue_id: "q_three",
                    turn_id: "t_atomic_abort",
                    message_id: "u_q_q_three",
                    visible_text: "atomic_abort_unique_fts_token",
                    badges: vec![],
                    tree_oid: Some("cafebabe"),
                },
                |_ev| {
                    Err(StoreError::InvalidArgument(
                        "simulated driver retirement".into(),
                    ))
                },
            );
        assert!(abort_res.is_err());
        let (evs_after_abort, _) = store
            .fetch_timeline_since("ag_q", 0, 10)
            .expect("fetch after abort");
        assert!(evs_after_abort.is_empty());
        assert!(
            store
                .search_daemon_messages_scoped("atomic_abort_unique_fts_token", Some("ag_q"), 10)
                .expect("fts after atomic abort")
                .is_empty()
        );
        let ag_after_abort = store.get_agent("ag_q").expect("get").expect("ag");
        assert_eq!(ag_after_abort.latest_seq, 0);
        assert_eq!(ag_after_abort.read_seq, 0);
        let ids_after_abort: Vec<String> = ag_after_abort
            .queued_prompts
            .iter()
            .map(|q| q.queue_id.clone())
            .collect();
        assert_eq!(ids_after_abort, vec!["q_three", "q_two", "q_one"]);

        let commit_res: Result<ProtectiveQueueCommitOutcome, StoreError> = store
            .commit_protective_queued_prompt_atomic(
                ProtectiveQueueCommitRequest {
                    agent_id: "ag_q",
                    queue_id: "q_three",
                    turn_id: "t_atomic_ok",
                    message_id: "u_q_q_three",
                    visible_text: "atomic_commit_unique_fts_token",
                    badges: vec![],
                    tree_oid: Some("cafebabe"),
                },
                |_ev| Ok(()),
            );
        let committed_ev = match commit_res.expect("atomic commit must succeed") {
            ProtectiveQueueCommitOutcome::Committed(ev) => *ev,
            other => panic!("expected Committed, got {other:?}"),
        };
        assert!(committed_ev.seq >= 2);
        assert_eq!(
            store
                .search_daemon_messages_scoped("atomic_commit_unique_fts_token", Some("ag_q"), 10)
                .expect("fts after atomic commit")
                .len(),
            1
        );
        let ag_after_commit = store.get_agent("ag_q").expect("get").expect("ag");
        assert_eq!(ag_after_commit.latest_seq, committed_ev.seq);
        assert_eq!(ag_after_commit.read_seq, committed_ev.seq);
        let ids_after_commit: Vec<String> = ag_after_commit
            .queued_prompts
            .iter()
            .map(|q| q.queue_id.clone())
            .collect();
        assert_eq!(ids_after_commit, vec!["q_two", "q_one"]);

        // R5-08: Distinct cross-device queue IDs created at the exact same millisecond both
        // persist cleanly without `INSERT OR REPLACE` overwriting the first device's prompt.
        let dev_a = store
            .enqueue_agent_prompt(
                "ag_q",
                "q_1234567890123_aaaa1111_1_deadbeef0001",
                "device A prompt",
                "device A prompt",
                &[],
            )
            .expect("enqueue dev A");
        let dev_b = store
            .enqueue_agent_prompt(
                "ag_q",
                "q_1234567890123_bbbb2222_1_cafebabe0002",
                "device B prompt",
                "device B prompt",
                &[],
            )
            .expect("enqueue dev B");
        assert_ne!(dev_a.queue_id, dev_b.queue_id);
        let ag_both = store.get_agent("ag_q").expect("get").expect("ag");
        assert!(
            ag_both
                .queued_prompts
                .iter()
                .any(|q| q.display_text == "device A prompt")
        );
        assert!(
            ag_both
                .queued_prompts
                .iter()
                .any(|q| q.display_text == "device B prompt")
        );
    }

    #[test]
    fn n22_01_and_r22_06_partial_index_benchmark_and_atomic_ambiguity() {
        let uniq = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("o_r22_store_{}_{uniq}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let db = dir.join("orbit.db");
        let store = OrbitStore::open(&db).expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_n22".into(),
                title: "N22".into(),
                cwd: dir.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        let mk_ag = |id: &str| AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_n22".into(),
            cwd: dir.to_string_lossy().to_string(),
            title: id.into(),
            provider: ProviderKind::Acp,
            acp_agent_id: None,
            has_pending_async_work: false,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            queued_prompts: Vec::new(),
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
        };
        store.upsert_agent(&mk_ag("ag_1k"), None).expect("ag_1k");
        store.upsert_agent(&mk_ag("ag_10k"), None).expect("ag_10k");
        store
            .upsert_agent(&mk_ag("ag_r22_06"), None)
            .expect("ag_r22_06");

        // --- N22-01 Part A: Verify SQLite uses the partial index
        // `idx_timeline_events_unseq_open_assistant` for cursor-advance backfill!
        {
            let conn = store.conn.lock().expect("lock");
            let mut stmt = conn
                .prepare(
                    "EXPLAIN QUERY PLAN
                     SELECT seq, payload_json
                     FROM timeline_events
                     WHERE agent_id = 'ag_10k'
                       AND event_type = 'assistant_message'
                       AND source_shim_seq = 0
                       AND json_extract(payload_json, '$.streaming') = 1",
                )
                .expect("explain");
            let details: Vec<String> = stmt
                .query_map([], |r| r.get::<_, String>(3))
                .expect("query plan")
                .flatten()
                .collect();
            assert!(
                details
                    .iter()
                    .any(|d| d.contains("idx_timeline_events_unseq_open_assistant")),
                "N22-01: cursor-advance backfill query must use partial index, plan={details:?}"
            );
        }

        // --- N22-01 Part B: Populate 1,000 and 10,000 finalized legacy (~1 KiB) rows and measure
        // 51 consecutive `set_agent_shim_cursor_for_generation` calls.
        let body_1k = "L".repeat(1024);
        let payload_fin = serde_json::to_string(&TimelinePayload::AssistantMessage {
            item_id: "legacy_fin".into(),
            text: body_1k.clone(),
            streaming: false,
        })
        .expect("ser");
        {
            let mut conn = store.conn.lock().expect("lock");
            let tx = conn.transaction().expect("tx");
            for (aid, seq_base, count) in
                [("ag_1k", 1i64, 1_000i64), ("ag_10k", 100_000i64, 10_000i64)]
            {
                let mut ins = tx
                    .prepare(
                        "INSERT INTO timeline_events (agent_id, seq, epoch, turn_id, timestamp, payload_json, event_type, coalesce_key, source_shim_seq, source_shim_gen)
                         VALUES (?1, ?2, 1, 't_hist', '2026-01-01T00:00:00Z', ?3, 'assistant_message', ?4, 0, '')",
                    )
                    .expect("prep");
                for i in 0..count {
                    ins.execute(params![
                        aid,
                        seq_base + i,
                        payload_fin,
                        format!("item_id:fin_{i}")
                    ])
                    .expect("ins");
                }
            }
            tx.commit().expect("commit bulk");
        }
        // Also insert 1 genuine unsequenced open legacy row on `ag_1k` to verify backfill still works!
        let _ = store
            .append_timeline_event_deduped_with_shim_source(
                "ag_1k",
                1,
                Some("t_open"),
                TimelinePayload::AssistantMessage {
                    item_id: "legacy_open_1".into(),
                    text: "still streaming".into(),
                    streaming: true,
                },
                0,
                "",
            )
            .expect("open legacy");

        store
            .reset_agent_shim_generation("ag_1k", "gen_1k")
            .expect("reset 1k");
        store
            .reset_agent_shim_generation("ag_10k", "gen_10k")
            .expect("reset 10k");

        let bench_51 = |aid: &str, shim_gen: &str| -> u128 {
            let mut samples = Vec::with_capacity(51);
            for seq in 1..=51u64 {
                let t0 = std::time::Instant::now();
                let updated = store
                    .set_agent_shim_cursor_for_generation(aid, shim_gen, seq)
                    .expect("advance cursor");
                assert!(updated);
                samples.push(t0.elapsed().as_micros());
            }
            samples.sort_unstable();
            samples[samples.len() / 2]
        };
        let med_1k_us = bench_51("ag_1k", "gen_1k");
        let med_10k_us = bench_51("ag_10k", "gen_10k");
        eprintln!(
            "N22-01 cursor-advance medians (51 calls): 1k_legacy={med_1k_us}us, 10k_legacy={med_10k_us}us"
        );
        // Verify the genuine open legacy row on `ag_1k` WAS backfilled with `source_shim_seq = 1`!
        let open_after =
            store.list_open_streaming_assistant_segments_with_source("ag_1k", Some("t_open"));
        assert_eq!(open_after.len(), 1);
        assert_eq!(open_after[0].source_shim_seq, 1);
        assert_eq!(open_after[0].source_shim_gen, "gen_1k");
        // 10k finalized legacy rows must remain flat O(1) (no 10x linear degradation).
        let allowed_10k_us = (med_1k_us.saturating_mul(4)).max(1_000);
        assert!(
            med_10k_us <= allowed_10k_us,
            "N22-01: 10k legacy finalized history cursor median ({med_10k_us}us) must stay flat vs 1k ({med_1k_us}us, cap={allowed_10k_us}us)"
        );

        // --- R22-06: Atomic rollback on Notice INSERT failure + self-heal for pre-existing marker.
        {
            let conn = store.conn.lock().expect("lock");
            conn.execute_batch(
                "CREATE TRIGGER trig_r22_06_fail_notice
                 BEFORE INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r22_06' AND NEW.event_type = 'notice'
                 BEGIN
                     SELECT RAISE(ABORT, 'injected_r22_06_notice_fail');
                 END;",
            )
            .expect("create trigger");
        }
        let fail_res = store.commit_ambiguous_legacy_segment_atomic(
            "ag_r22_06",
            "acp_msg_t1_1",
            Some("t1"),
            "AAA-prefix",
            272,
            18,
        );
        assert!(
            fail_res.is_err(),
            "R22-06: Notice INSERT failure must propagate Err"
        );
        assert!(
            store.list_ambiguous_legacy_segments("ag_r22_06").is_empty(),
            "R22-06: failed atomic commit must roll back ambiguous_legacy_segments marker"
        );
        assert!(
            !store.has_legacy_reconcile_notice("ag_r22_06", "acp_msg_t1_1"),
            "R22-06: no Notice committed on rollback"
        );
        {
            let conn = store.conn.lock().expect("lock");
            conn.execute_batch("DROP TRIGGER trig_r22_06_fail_notice;")
                .expect("drop trigger");
        }
        let (preserved, notice) = store
            .commit_ambiguous_legacy_segment_atomic(
                "ag_r22_06",
                "acp_msg_t1_1",
                Some("t1"),
                "AAA-prefix",
                272,
                18,
            )
            .expect("atomic commit after recovery");
        assert!(preserved.is_some());
        assert!(notice.is_some());
        assert!(
            store
                .list_ambiguous_legacy_segments("ag_r22_06")
                .contains("acp_msg_t1_1")
        );
        assert!(store.has_legacy_reconcile_notice("ag_r22_06", "acp_msg_t1_1"));

        // Second commit is idempotent (no duplicate Notice).
        let (_, notice_dup) = store
            .commit_ambiguous_legacy_segment_atomic(
                "ag_r22_06",
                "acp_msg_t1_1",
                Some("t1"),
                "AAA-prefix",
                272,
                18,
            )
            .expect("idempotent commit");
        assert!(notice_dup.is_none());

        // Pre-existing half-committed marker (flag without Notice) self-heals to exactly 1 Notice!
        store
            .record_ambiguous_legacy_segment("ag_r22_06", "acp_msg_t2_1", Some("t2"), 300, 40)
            .expect("seed half-committed flag");
        assert!(!store.has_legacy_reconcile_notice("ag_r22_06", "acp_msg_t2_1"));
        let healed_1 = store
            .ensure_ambiguous_legacy_reconcile_notices("ag_r22_06")
            .expect("self-heal");
        assert_eq!(healed_1.len(), 1);
        assert!(store.has_legacy_reconcile_notice("ag_r22_06", "acp_msg_t2_1"));
        let healed_2 = store
            .ensure_ambiguous_legacy_reconcile_notices("ag_r22_06")
            .expect("self-heal idempotent");
        assert!(healed_2.is_empty());

        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn r23_02_get_resolved_permission_decision_reads_table_and_timeline_fallback() {
        let dir = std::env::temp_dir().join(format!("orbit_r23_02_store_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let db = dir.join("orbit.db");
        let store = OrbitStore::open(&db).expect("open store");
        let now = Utc::now();
        let ws = WorkspaceSummary {
            workspace_id: "ws_r23_02".into(),
            title: "R23-02 Store".into(),
            cwd: dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        };
        store.upsert_workspace(&ws).expect("upsert ws");
        let agent = AgentSummary {
            agent_id: "ag_r23_02".into(),
            workspace_id: "ws_r23_02".into(),
            cwd: dir.to_string_lossy().to_string(),
            title: "R23-02 Store".into(),
            provider: ProviderKind::Acp,
            acp_agent_id: None,
            has_pending_async_work: false,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            queued_prompts: Vec::new(),
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
        };
        store.upsert_agent(&agent, None).expect("upsert agent");

        assert_eq!(
            store
                .get_resolved_permission_decision("ag_r23_02", "perm_missing")
                .expect("missing"),
            None
        );

        // Primary path: `resolved_permission_requests` committed by `commit_permission_resolution_atomic`.
        let _ = store
            .commit_permission_resolution_atomic(
                "ag_r23_02",
                "perm_table",
                "deny",
                "gen_1",
                5,
                "20",
                true,
            )
            .expect("commit atomic");
        assert_eq!(
            store
                .get_resolved_permission_decision("ag_r23_02", "perm_table")
                .expect("from table")
                .as_deref(),
            Some("deny")
        );

        // Fallback path: legacy / timeline-only `permission_resolved` without a table row.
        let _ = store
            .append_timeline_event(
                "ag_r23_02",
                1,
                Some("turn_1"),
                TimelinePayload::PermissionResolved {
                    request_id: "perm_timeline_only".into(),
                    decision: "allow".into(),
                },
            )
            .expect("append timeline");
        assert_eq!(
            store
                .get_resolved_permission_decision("ag_r23_02", "perm_timeline_only")
                .expect("from timeline fallback")
                .as_deref(),
            Some("allow")
        );

        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn r35_01_02_shim_rpc_id_watermarks_survive_pruning_and_rollback_on_trigger_rejection() {
        let dir =
            std::env::temp_dir().join(format!("orbit_r35_store_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let db_path = dir.join("orbit.db");
        let store = OrbitStore::open(&db_path).expect("open store");

        let user_ver: i64 = {
            let conn = store.conn.lock().expect("lock");
            conn.query_row("PRAGMA user_version", [], |r| r.get(0))
                .expect("user_version")
        };
        assert_eq!(user_ver, 6);

        let now = Utc::now();
        let ws = WorkspaceSummary {
            workspace_id: "ws_r35_store".into(),
            title: "R35 Store".into(),
            cwd: "/tmp".into(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        };
        store.upsert_workspace(&ws).expect("upsert ws");
        let ag = AgentSummary {
            agent_id: "ag_r35_wm".into(),
            workspace_id: "ws_r35_store".into(),
            cwd: "/tmp".into(),
            title: "R35 WM".into(),
            provider: ProviderKind::Acp,
            acp_agent_id: None,
            has_pending_async_work: false,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            queued_prompts: Vec::new(),
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
        };
        store.upsert_agent(&ag, None).expect("upsert agent");
        store
            .reset_agent_shim_generation_with_instance("ag_r35_wm", "gen_1", "inst_1")
            .expect("reset gen");

        // Fresh watermark starts absent (`None`), then advances strictly monotonically:
        // 1 (init) -> 2 (session/new) -> 3 (prompt) -> reattach 100_000 -> pruned -> 100_001!
        assert_eq!(
            store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
            None
        );
        assert_eq!(
            store
                .reserve_shim_rpc_id("ag_r35_wm", "gen_1", "inst_1", 1)
                .expect("init"),
            1
        );
        assert_eq!(
            store
                .reserve_shim_rpc_id("ag_r35_wm", "gen_1", "inst_1", 2)
                .expect("sess"),
            2
        );
        let p1 = store
            .reserve_and_persist_shim_rpc_binding(
                "ag_r35_wm",
                "gen_1",
                "inst_1",
                3,
                "prompt",
                "turn_a",
                "session/prompt",
            )
            .expect("p1");
        assert_eq!(p1, 3);
        store
            .mark_shim_rpc_binding_resolved("ag_r35_wm", "gen_1", "inst_1", "n:3", 4)
            .expect("resolve 3");
        assert!(
            store
                .set_agent_shim_cursor_for_generation("ag_r35_wm", "gen_1", 4)
                .expect("cursor 4")
        );
        assert!(
            store
                .list_shim_rpc_bindings("ag_r35_wm", "gen_1", "inst_1")
                .is_empty()
        );
        assert_eq!(
            store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
            Some(4)
        );

        // Cold reattach #1 with floor 100_000 -> allocates 100_000, advances watermark to 100_001.
        let p2 = store
            .reserve_and_persist_shim_rpc_binding(
                "ag_r35_wm",
                "gen_1",
                "inst_1",
                100_000,
                "prompt",
                "turn_b",
                "session/prompt",
            )
            .expect("p2");
        assert_eq!(p2, 100_000);
        store
            .mark_shim_rpc_binding_resolved("ag_r35_wm", "gen_1", "inst_1", "n:100000", 6)
            .expect("resolve 100000");
        assert!(
            store
                .set_agent_shim_cursor_for_generation("ag_r35_wm", "gen_1", 6)
                .expect("cursor 6")
        );
        assert!(
            store
                .list_shim_rpc_bindings("ag_r35_wm", "gen_1", "inst_1")
                .is_empty()
        );
        assert_eq!(
            store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
            Some(100_001)
        );

        // Cold reattach #2 with floor 100_000 MUST allocate 100_001 (NEVER repeat 100_000!).
        let p3 = store
            .reserve_and_persist_shim_rpc_binding(
                "ag_r35_wm",
                "gen_1",
                "inst_1",
                100_000,
                "prompt",
                "turn_c",
                "session/prompt",
            )
            .expect("p3");
        assert_eq!(p3, 100_001);
        assert_eq!(
            store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
            Some(100_002)
        );

        // Trigger rejecting ONLY `method = 'session/set_model'` rolls back atomically while
        // `session/prompt` still succeeds!
        {
            let conn = store.conn.lock().expect("lock");
            conn.execute(
                "CREATE TRIGGER reject_set_model BEFORE INSERT ON shim_rpc_bindings
                 WHEN NEW.method = 'session/set_model'
                 BEGIN
                     SELECT RAISE(ABORT, 'blocked session/set_model');
                 END;",
                [],
            )
            .expect("trigger");
        }
        assert!(
            store
                .reserve_and_persist_shim_rpc_binding(
                    "ag_r35_wm",
                    "gen_1",
                    "inst_1",
                    100_002,
                    "control",
                    "",
                    "session/set_model",
                )
                .is_err()
        );
        assert_eq!(
            store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
            Some(100_002),
            "rejected insert must roll back watermark"
        );
        // R36-02: Atomic batch where item 1 (`session/set_mode`) is allowed and item 2
        // (`session/set_model`) is rejected MUST roll back BOTH rows AND watermark!
        assert!(
            store
                .reserve_and_persist_shim_rpc_bindings_batch(
                    "ag_r35_wm",
                    "gen_1",
                    "inst_1",
                    100_002,
                    &[
                        ("control", "", "session/set_mode"),
                        ("control", "", "session/set_model"),
                    ],
                )
                .is_err()
        );
        assert_eq!(
            store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
            Some(100_002),
            "R36-02: rejected batch must roll back watermark"
        );
        assert_eq!(
            store
                .list_shim_rpc_bindings("ag_r35_wm", "gen_1", "inst_1")
                .len(),
            1,
            "R36-02: rejected batch must leave 0 new bindings (only prior p3)"
        );
        // Clean batch with 2 allowed items allocates contiguous IDs atomically.
        let batch_ids = store
            .reserve_and_persist_shim_rpc_bindings_batch(
                "ag_r35_wm",
                "gen_1",
                "inst_1",
                100_002,
                &[
                    ("control", "", "session/set_mode"),
                    ("control", "", "session/set_config_option"),
                ],
            )
            .expect("allowed batch succeeds");
        assert_eq!(batch_ids, vec![100_002, 100_003]);
        assert_eq!(
            store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
            Some(100_004)
        );
        assert_eq!(
            store
                .list_shim_rpc_bindings("ag_r35_wm", "gen_1", "inst_1")
                .len(),
            3
        );
        let p4 = store
            .reserve_and_persist_shim_rpc_binding(
                "ag_r35_wm",
                "gen_1",
                "inst_1",
                100_002,
                "prompt",
                "turn_d",
                "session/prompt",
            )
            .expect("prompt still persists");
        assert_eq!(p4, 100_004);

        store.delete_agent("ag_r35_wm").expect("delete agent");
        assert_eq!(
            store.get_shim_rpc_id_watermark("ag_r35_wm", "gen_1", "inst_1"),
            None
        );
        assert!(
            store
                .list_shim_rpc_bindings("ag_r35_wm", "gen_1", "inst_1")
                .is_empty()
        );

        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn r37_01_02_control_operations_atomic_persist_settle_and_reconcile() {
        let dir = std::env::temp_dir().join(format!("orbit_r37_ops_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let db = dir.join("orbit.db");
        let store = OrbitStore::open(&db).expect("open");
        let now = Utc::now();
        let ws = WorkspaceSummary {
            workspace_id: "ws_r37".into(),
            title: "R37".into(),
            cwd: dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        };
        store.upsert_workspace(&ws).expect("ws");
        let ag = AgentSummary {
            agent_id: "ag_r37".into(),
            workspace_id: "ws_r37".into(),
            cwd: dir.to_string_lossy().to_string(),
            title: "R37".into(),
            provider: ProviderKind::Acp,
            acp_agent_id: None,
            has_pending_async_work: false,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            queued_prompts: Vec::new(),
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
        };
        store.upsert_agent(&ag, None).expect("ag");

        // 1. Atomic batch persists bindings + control_operations (`reserved`) + stamped payloads!
        let plan_json = serde_json::to_string(&SessionMode::Plan).expect("ser");
        let rows = store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r37",
                "gen_1",
                "inst_1",
                4,
                Some("ctrl_op_1"),
                &[
                    ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_mode",
                        target_field: "mode",
                        target_value: &plan_json,
                        wire_template_json:
                            r#"{"jsonrpc":"2.0","method":"session/set_mode","params":{"modeId":"plan"}}"#,
                    },
                    ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "new37",
                        wire_template_json:
                            r#"{"jsonrpc":"2.0","method":"session/set_model","params":{"modelId":"new37"}}"#,
                    },
                ],
            )
            .expect("batch");
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].0, 4);
        assert_eq!(rows[1].0, 5);
        assert!(rows[1].2.contains("\"id\":5"));
        let pending_init = store.list_pending_shim_control_operations("ag_r37", "gen_1", "inst_1");
        assert_eq!(pending_init.len(), 2);
        assert_eq!(pending_init[0].status, "reserved");
        assert_eq!(pending_init[1].status, "reserved");
        assert!(
            store
                .mark_shim_control_op_item_dispatched("ctrl_op_1", 0)
                .expect("dispatch 0")
        );
        // Deduplicated at-most-once guard: second mark returns false!
        assert!(
            !store
                .mark_shim_control_op_item_dispatched("ctrl_op_1", 0)
                .expect("dispatch 0 dup")
        );

        // 2. Settling item 0 (`applied`) updates `agents.mode_json` AND yields next reserved item 1!
        let s0 = store
            .settle_shim_control_op_item("ag_r37", "gen_1", "inst_1", "n:4", "applied", "", 10)
            .expect("settle 0")
            .expect("some");
        assert_eq!(s0.item.status, "applied");
        assert!(s0.applied_to_agent);
        assert_eq!(s0.next_reserved_item.as_ref().map(|n| n.sub_index), Some(1));
        assert_eq!(
            store.get_agent("ag_r37").expect("get").expect("ag").mode,
            SessionMode::Plan
        );
        assert_eq!(
            store.get_agent("ag_r37").expect("get").expect("ag").model,
            None
        );

        // Cold-reattach recovery scan finds resumable item 1 when item 0 is applied & item 1 reserved!
        let resumable = store
            .reconcile_and_list_resumable_shim_control_ops("ag_r37", "gen_1", "inst_1")
            .expect("reconcile");
        assert_eq!(resumable.len(), 1);
        assert_eq!(resumable[0].sub_index, 1);
        assert!(
            store
                .mark_shim_control_op_item_dispatched("ctrl_op_1", 1)
                .expect("dispatch 1")
        );

        // 3. Settling item 1 (`rejected`) marks op rejected and leaves `agents.model == None`!
        let s1 = store
            .settle_shim_control_op_item(
                "ag_r37",
                "gen_1",
                "inst_1",
                "n:5",
                "rejected",
                "-32602: model unavailable",
                11,
            )
            .expect("settle 1")
            .expect("some");
        assert_eq!(s1.item.status, "rejected");
        assert!(!s1.applied_to_agent);
        assert_eq!(s1.item.error_message, "-32602: model unavailable");
        assert_eq!(
            store.get_agent("ag_r37").expect("get").expect("ag").model,
            None
        );

        // 4. Lookup by op_id returns both settled rows with aggregate `partially_applied`.
        let items = store
            .get_shim_control_operation_by_op_id("ctrl_op_1")
            .expect("get op");
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].status, "applied");
        assert_eq!(items[1].status, "rejected");
        assert_eq!(
            compute_control_op_aggregate_status(&items),
            "partially_applied"
        );
        assert!(
            store
                .list_pending_shim_control_operations("ag_r37", "gen_1", "inst_1")
                .is_empty()
        );

        // 4b. Rejecting step 0 atomically cancels reserved step 1 inside the SAME IMMEDIATE tx!
        let rows_rej = store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r37",
                "gen_1",
                "inst_1",
                6,
                Some("ctrl_op_rej_batch"),
                &[
                    ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_mode",
                        target_field: "mode",
                        target_value: &plan_json,
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_mode"}"#,
                    },
                    ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "never-sent",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    },
                ],
            )
            .expect("batch rej");
        assert_eq!(rows_rej[0].0, 6);
        assert_eq!(rows_rej[1].0, 7);
        assert!(
            store
                .mark_shim_control_op_item_dispatched("ctrl_op_rej_batch", 0)
                .expect("disp 0")
        );
        let sr0 = store
            .settle_shim_control_op_item(
                "ag_r37",
                "gen_1",
                "inst_1",
                "n:6",
                "rejected",
                "mode rejected",
                12,
            )
            .expect("settle rej 0")
            .expect("some");
        assert_eq!(sr0.item.status, "rejected");
        assert!(sr0.next_reserved_item.is_none());
        let rej_items = store
            .get_shim_control_operation_by_op_id("ctrl_op_rej_batch")
            .expect("get rej");
        assert_eq!(rej_items[0].status, "rejected");
        assert_eq!(rej_items[1].status, "cancelled");
        assert_eq!(compute_control_op_aggregate_status(&rej_items), "rejected");

        // 5. Out-of-order late apply for older rpc_id cannot overwrite newer applied model!
        let ids2 = store
            .reserve_and_persist_control_op_batch(
                "ag_r37",
                "gen_1",
                "inst_1",
                8,
                Some("ctrl_op_old"),
                &[("control", "", "session/set_model", "model", "older")],
            )
            .expect("old");
        let ids3 = store
            .reserve_and_persist_control_op_batch(
                "ag_r37",
                "gen_1",
                "inst_1",
                9,
                Some("ctrl_op_new"),
                &[("control", "", "session/set_model", "model", "newer")],
            )
            .expect("new");
        assert_eq!(ids2, vec![8]);
        assert_eq!(ids3, vec![9]);
        let s_new = store
            .settle_shim_control_op_item("ag_r37", "gen_1", "inst_1", "n:9", "applied", "", 20)
            .expect("settle new")
            .expect("some");
        assert!(s_new.applied_to_agent);
        assert_eq!(
            store
                .get_agent("ag_r37")
                .expect("get")
                .expect("ag")
                .model
                .as_deref(),
            Some("newer")
        );
        let s_old = store
            .settle_shim_control_op_item("ag_r37", "gen_1", "inst_1", "n:8", "applied", "", 21)
            .expect("settle old")
            .expect("some");
        assert!(!s_old.applied_to_agent);
        assert_eq!(
            store
                .get_agent("ag_r37")
                .expect("get")
                .expect("ag")
                .model
                .as_deref(),
            Some("newer"),
            "late older applied op must not overwrite newer applied model"
        );

        store.delete_agent("ag_r37").expect("delete");
        assert!(
            store
                .get_shim_control_operation_by_op_id("ctrl_op_1")
                .expect("after delete")
                .is_empty()
        );
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn r39_01_02_03_04_store_supersede_resend_dead_exit_and_0600_handoff() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_store_r39_{}_{}",
            std::process::id(),
            Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let db = dir.join("r39.db");
        let store = OrbitStore::open(&db).expect("open");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_r39".into(),
                title: "ws".into(),
                cwd: dir.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_r39".into(),
                    workspace_id: "ws_r39".into(),
                    cwd: dir.to_string_lossy().to_string(),
                    title: "R39".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    latest_seq: 0,
                    created_at: now,
                    updated_at: now,
                    effort: None,
                    parent_host_id: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    timeline_epoch: 0,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    fast_mode: false,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                None,
            )
            .expect("agent");

        // R39-01: Op1 (model=old, effort=high, mode=plan) vs Op2 (model=new, effort=low).
        // When Op2 applies effort=low, claiming Op1's effort=high must atomically cancel it as
        // Superseded and return Op1's non-superseded next_reserved_item (mode=plan)!
        let high_json = serde_json::to_string(&ReasoningEffort::High).expect("high");
        let low_json = serde_json::to_string(&ReasoningEffort::Low).expect("low");
        let plan_json = serde_json::to_string(&SessionMode::Plan).expect("plan");
        store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r39",
                "g1",
                "i1",
                1,
                Some("op1"),
                &[
                    ControlOpBatchItem {
                        kind: "control_claude",
                        turn_id: "",
                        method: "set_model",
                        target_field: "model",
                        target_value: "old",
                        wire_template_json: r#"{"type":"control_request","request":{"subtype":"set_model","model":"old"}}"#,
                    },
                    ControlOpBatchItem {
                        kind: "control_claude",
                        turn_id: "",
                        method: "apply_flag_settings",
                        target_field: "effort",
                        target_value: &high_json,
                        wire_template_json: r#"{"type":"control_request","request":{"subtype":"apply_flag_settings"}}"#,
                    },
                    ControlOpBatchItem {
                        kind: "control_claude",
                        turn_id: "",
                        method: "set_permission_mode",
                        target_field: "mode",
                        target_value: &plan_json,
                        wire_template_json: r#"{"type":"control_request","request":{"subtype":"set_permission_mode"}}"#,
                    },
                ],
            )
            .expect("op1");
        store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r39",
                "g1",
                "i1",
                4,
                Some("op2"),
                &[
                    ControlOpBatchItem {
                        kind: "control_claude",
                        turn_id: "",
                        method: "set_model",
                        target_field: "model",
                        target_value: "new",
                        wire_template_json: r#"{"type":"control_request","request":{"subtype":"set_model","model":"new"}}"#,
                    },
                    ControlOpBatchItem {
                        kind: "control_claude",
                        turn_id: "",
                        method: "apply_flag_settings",
                        target_field: "effort",
                        target_value: &low_json,
                        wire_template_json: r#"{"type":"control_request","request":{"subtype":"apply_flag_settings"}}"#,
                    },
                ],
            )
            .expect("op2");
        assert_eq!(
            store
                .claim_shim_control_op_item_for_dispatch("op1", 0, false)
                .expect("claim op1.0"),
            ControlOpDispatchClaim::Claimed
        );
        assert_eq!(
            store
                .claim_shim_control_op_item_for_dispatch("op2", 0, false)
                .expect("claim op2.0"),
            ControlOpDispatchClaim::Claimed
        );
        store
            .settle_shim_control_op_item("ag_r39", "g1", "i1", "ctrl_4", "applied", "", 10)
            .expect("settle op2.0");
        assert_eq!(
            store
                .claim_shim_control_op_item_for_dispatch("op2", 1, false)
                .expect("claim op2.1"),
            ControlOpDispatchClaim::Claimed
        );
        store
            .settle_shim_control_op_item("ag_r39", "g1", "i1", "ctrl_5", "applied", "", 11)
            .expect("settle op2.1");

        // Now op1.0 settles (superseded on model -> applied_to_agent = false); claiming op1.1 MUST
        // return Superseded { newer_op_id: "op2", next_reserved_item: Some(op1.2 mode) }!
        let s_op1_0 = store
            .settle_shim_control_op_item("ag_r39", "g1", "i1", "ctrl_1", "applied", "", 12)
            .expect("settle op1.0")
            .expect("some");
        assert!(!s_op1_0.applied_to_agent);
        let claim_1 = store
            .claim_shim_control_op_item_for_dispatch("op1", 1, false)
            .expect("claim op1.1");
        match claim_1 {
            ControlOpDispatchClaim::Superseded {
                newer_op_id,
                reason,
                next_reserved_item,
            } => {
                assert_eq!(newer_op_id, "op2");
                assert!(reason.starts_with(CONTROL_OP_SUPERSEDED_PREFIX));
                assert_eq!(next_reserved_item.as_ref().map(|i| i.sub_index), Some(2));
            }
            other => panic!("expected Superseded, got {other:?}"),
        }
        // Reconcile scan must NOT cancel op1.2 just because op1.1 was superseded!
        let (disp, res) = store
            .reconcile_and_list_pending_shim_control_ops("ag_r39", "g1", "i1")
            .expect("reconcile");
        assert!(disp.is_empty());
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].sub_index, 2);

        // R39-02: claim op1.2 -> dispatched, then allow_dispatched_resend=true permits re-send!
        assert_eq!(
            store
                .claim_shim_control_op_item_for_dispatch("op1", 2, false)
                .expect("claim op1.2"),
            ControlOpDispatchClaim::Claimed
        );
        assert_eq!(
            store
                .claim_shim_control_op_item_for_dispatch("op1", 2, false)
                .expect("dup claim"),
            ControlOpDispatchClaim::NotClaimable
        );
        assert_eq!(
            store
                .claim_shim_control_op_item_for_dispatch("op1", 2, true)
                .expect("resend claim"),
            ControlOpDispatchClaim::Claimed
        );

        // R39-04 + R39-03: persist 0600 handoff record for op1.2, prove dead-agent cleanup protects
        // it while failing unprotected op3, then replay handoff to settle + delete file!
        store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r39",
                "g1",
                "i1",
                6,
                Some("op3"),
                &[
                    ControlOpBatchItem {
                        kind: "control_claude",
                        turn_id: "",
                        method: "set_model",
                        target_field: "model",
                        target_value: "dead-m",
                        wire_template_json: r#"{"type":"control_request"}"#,
                    },
                    ControlOpBatchItem {
                        kind: "control_claude",
                        turn_id: "",
                        method: "set_permission_mode",
                        target_field: "mode",
                        target_value: &plan_json,
                        wire_template_json: r#"{"type":"control_request"}"#,
                    },
                ],
            )
            .expect("op3");
        assert_eq!(
            store
                .claim_shim_control_op_item_for_dispatch("op3", 0, false)
                .expect("claim op3.0"),
            ControlOpDispatchClaim::Claimed
        );
        let handoff_rec = DurableControlSettlementRecord {
            version: 1,
            agent_id: "ag_r39".into(),
            shim_generation_id: "g1".into(),
            shim_instance_id: "i1".into(),
            op_id: "op1".into(),
            sub_index: 2,
            rpc_key: "ctrl_3".into(),
            frame_seq: 19,
            target_field: "mode".into(),
            target_value: plan_json.clone(),
            status: "applied".into(),
            error_message: String::new(),
        };
        store
            .persist_control_settlement_handoff(&handoff_rec)
            .expect("persist handoff");
        let handoff_path = store.control_settlement_handoff_path().expect("path");
        assert!(handoff_path.exists());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&handoff_path)
                .expect("meta")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }
        let excluded = vec![("g1".into(), "i1".into(), "ctrl_3".into())];
        let dead_changed = store
            .fail_pending_shim_control_ops_for_dead_agent(
                "ag_r39",
                None,
                &excluded,
                "shim exited offline",
            )
            .expect("dead cleanup");
        assert_eq!(dead_changed, 2);
        let op3_items = store
            .get_shim_control_operation_by_op_id("op3")
            .expect("op3 items");
        assert_eq!(op3_items[0].status, "write_failed");
        assert_eq!(op3_items[1].status, "cancelled");
        // op1.2 remained protected as dispatched until handoff replay!
        let op1_before = store
            .get_shim_control_operation_by_op_id("op1")
            .expect("op1 before");
        assert_eq!(op1_before[2].status, "dispatched");
        let (replayed, updated_aids) = store
            .replay_control_settlement_handoff(None)
            .expect("replay handoff");
        assert_eq!(replayed, 1);
        assert_eq!(updated_aids, vec!["ag_r39".to_string()]);
        assert!(
            !handoff_path.exists(),
            "handoff file must be deleted once empty"
        );
        let op1_after = store
            .get_shim_control_operation_by_op_id("op1")
            .expect("op1 after");
        assert_eq!(op1_after[0].status, "applied");
        assert_eq!(op1_after[1].status, "cancelled");
        assert_eq!(op1_after[2].status, "applied");
        assert_eq!(op1_after[2].resolved_at_shim_seq, 19);
        assert_eq!(
            compute_control_op_aggregate_status(&op1_after),
            "partially_applied"
        );
        let ag = store.get_agent("ag_r39").expect("get").expect("ag");
        assert_eq!(ag.model.as_deref(), Some("new"));
        assert_eq!(ag.effort, Some(ReasoningEffort::Low));
        assert_eq!(ag.mode, SessionMode::Plan);

        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn r40_04_05_cross_instance_field_version_and_fail_closed_spill_handoff() {
        use std::os::unix::fs::PermissionsExt;

        let dir =
            std::env::temp_dir().join(format!("orbit-store-r40-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let db = dir.join("r40.db");
        let store = OrbitStore::open(&db).expect("open db");
        let uv: i64 = store
            .conn
            .lock()
            .expect("lock")
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("uv");
        assert_eq!(uv, 6, "R40-04 must NOT bump PRAGMA user_version from 6");

        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_r40".into(),
                title: "R40".into(),
                cwd: dir.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_r40".into(),
                    workspace_id: "ws_r40".into(),
                    cwd: dir.to_string_lossy().to_string(),
                    title: "R40".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    latest_seq: 0,
                    created_at: now,
                    updated_at: now,
                    effort: None,
                    parent_host_id: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    timeline_epoch: 0,
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    fast_mode: false,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                None,
            )
            .expect("ag");

        // R40-04: Old instance inst_1 reserves RPC 3 (`m-native`), goes to handoff.
        let r1 = store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r40",
                "g1",
                "inst_1",
                3,
                Some("op_old_inst1"),
                &[ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "m-native",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                }],
            )
            .expect("reserve old");
        assert_eq!(r1[0].0, 3);
        assert_eq!(
            store
                .claim_shim_control_op_item_for_dispatch("op_old_inst1", 0, false)
                .expect("claim old"),
            ControlOpDispatchClaim::Claimed
        );
        store
            .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                version: 1,
                agent_id: "ag_r40".into(),
                shim_generation_id: "g1".into(),
                shim_instance_id: "inst_1".into(),
                op_id: "op_old_inst1".into(),
                sub_index: 0,
                rpc_key: "n:3".into(),
                frame_seq: 3,
                target_field: "model".into(),
                target_value: "m-native".into(),
                status: "applied".into(),
                error_message: String::new(),
            })
            .expect("persist old handoff");

        // New instance inst_2 ALSO allocates RPC 3 (`newer40`) and commits `applied`!
        let r2 = store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r40",
                "g2",
                "inst_2",
                3,
                Some("op_new_inst2"),
                &[ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "newer40",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                }],
            )
            .expect("reserve new");
        assert_eq!(r2[0].0, 3);
        assert_eq!(
            store
                .claim_shim_control_op_item_for_dispatch("op_new_inst2", 0, false)
                .expect("claim new"),
            ControlOpDispatchClaim::Claimed
        );
        let out_new = store
            .settle_shim_control_op_item("ag_r40", "g2", "inst_2", "n:3", "applied", "", 3)
            .expect("settle new")
            .expect("some");
        assert!(out_new.applied_to_agent);
        assert_eq!(
            store
                .get_agent("ag_r40")
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("newer40")
        );

        // R40-05: chmod 000 primary handoff file -> inspect reports had_io_error == true!
        let primary = store.control_settlement_handoff_path().expect("primary");
        assert!(primary.exists());
        std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o000))
            .expect("chmod 000");
        let insp_err = store.inspect_control_settlement_handoff(Some("ag_r40"));
        assert!(
            insp_err.had_io_error,
            "R40-05: chmod 000 primary handoff MUST report had_io_error = true"
        );

        // Persist a second handoff (`other40` on effort) while primary is chmod 000 ->
        // MUST spill into an isolated 0600 file WITHOUT touching or overwriting primary!
        store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r40",
                "g2",
                "inst_2",
                4,
                Some("op_other40"),
                &[ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_config_option",
                    target_field: "effort",
                    target_value: r#""high""#,
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_config_option"}"#,
                }],
            )
            .expect("reserve other40");
        assert_eq!(
            store
                .claim_shim_control_op_item_for_dispatch("op_other40", 0, false)
                .expect("claim other40"),
            ControlOpDispatchClaim::Claimed
        );
        store
            .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                version: 1,
                agent_id: "ag_r40".into(),
                shim_generation_id: "g2".into(),
                shim_instance_id: "inst_2".into(),
                op_id: "op_other40".into(),
                sub_index: 0,
                rpc_key: "n:4".into(),
                frame_seq: 4,
                target_field: "effort".into(),
                target_value: r#""high""#.into(),
                status: "applied".into(),
                error_message: String::new(),
            })
            .expect("persist other40 spill");

        // Replay while primary is STILL chmod 000: spill settles (`other40` applied + spill deleted),
        // primary remains untouched, and report.had_io_error == true!
        let rep1 = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep1");
        assert!(
            rep1.had_io_error,
            "primary chmod 000 must still report had_io_error"
        );
        assert_eq!(
            rep1.settled_count, 1,
            "spill record other40 must settle cleanly"
        );
        assert!(
            primary.exists(),
            "primary file must NOT be deleted or overwritten"
        );

        // Restore chmod 600 on primary -> replay settles old `op_old_inst1` as `applied`,
        // deletes primary (0 handoff files remain), AND `agents.model` STRICTLY STAYS `newer40`!
        std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o600))
            .expect("chmod 600");
        let rep2 = store
            .replay_control_settlement_handoff_report(None)
            .expect("rep2");
        assert!(!rep2.had_io_error);
        assert_eq!(rep2.settled_count, 1);
        assert!(
            !primary.exists(),
            "primary file must be reclaimed once settled"
        );
        let old_op = store
            .get_shim_control_operation_by_op_id("op_old_inst1")
            .expect("old op");
        assert_eq!(old_op[0].status, "applied");
        assert_eq!(old_op[0].resolved_at_shim_seq, 3);
        let other_op = store
            .get_shim_control_operation_by_op_id("op_other40")
            .expect("other op");
        assert_eq!(other_op[0].status, "applied");
        let ag_final = store.get_agent("ag_r40").expect("g").expect("a");
        assert_eq!(
            ag_final.model.as_deref(),
            Some("newer40"),
            "R40-04: delayed old-instance m-native MUST NOT regress agents.model from newer40!"
        );
        assert_eq!(ag_final.effort, Some(ReasoningEffort::High));

        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn r41_03_04_05_legacy_op_seq_migration_reclaim_tracking_and_sealed_handoff() {
        use std::os::unix::fs::PermissionsExt as _;

        let dir =
            std::env::temp_dir().join(format!("orbit_r41_store_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let db = dir.join("r41.db");

        // (1) R41-03: Construct a genuine pre-R40 schema database (WITHOUT `op_seq` or
        // `agent_field_versions` or `shim_response_reclaimed`) containing TWO in-flight same-
        // instance `dispatched` model updates (RPC 4 -> first41, RPC 5 -> second41), plus a
        // cross-instance scenario!
        for reverse_order in [false, true] {
            let db_case = dir.join(if reverse_order {
                "r41_03_rev.db"
            } else {
                "r41_03_fwd.db"
            });
            {
                let seed = OrbitStore::open(&db_case).expect("seed open");
                let now = Utc::now();
                seed.upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r41".into(),
                    title: "R41".into(),
                    cwd: "/tmp".into(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("ws");
                seed.upsert_agent(
                    &AgentSummary {
                        agent_id: "ag_r41_03".into(),
                        workspace_id: "ws_r41".into(),
                        cwd: "/tmp".into(),
                        title: "R41".into(),
                        provider: ProviderKind::Acp,
                        acp_agent_id: None,
                        has_pending_async_work: false,
                        model: None,
                        effort: None,
                        fast_mode: false,
                        mode: SessionMode::Default,
                        status: AgentStatus::Idle,
                        parent_agent_id: None,
                        parent_host_id: None,
                        archived_at: None,
                        background: false,
                        auto_archive: false,
                        profile_id: None,
                        labels: HashMap::new(),
                        attention: AttentionState::None,
                        last_activity_at: Some(now),
                        last_human_prompt_at: None,
                        read_seq: 0,
                        is_pinned: false,
                        pinned_order: 0,
                        handle: None,
                        cluster_suggestion: None,
                        task_summary: None,
                        forked_from_agent_id: None,
                        forked_at_seq: None,
                        queued_prompts: Vec::new(),
                        latest_seq: 0,
                        timeline_epoch: 0,
                        created_at: now,
                        updated_at: now,
                    },
                    None,
                )
                .expect("ag");
            }
            // Strip `op_seq`, `shim_response_reclaimed`, and `agent_field_versions` to exact pre-R40 schema!
            {
                let conn = rusqlite::Connection::open(&db_case).expect("raw conn");
                conn.execute_batch(
                    "DROP TABLE agent_field_versions;
                     DROP TABLE shim_control_operations;
                     CREATE TABLE shim_control_operations (
                         op_id                TEXT NOT NULL,
                         sub_index            INTEGER NOT NULL DEFAULT 0,
                         agent_id             TEXT NOT NULL,
                         shim_generation_id   TEXT NOT NULL,
                         shim_instance_id     TEXT NOT NULL DEFAULT '',
                         rpc_key              TEXT NOT NULL,
                         rpc_id_num           INTEGER NOT NULL DEFAULT 0,
                         method               TEXT NOT NULL DEFAULT '',
                         target_field         TEXT NOT NULL DEFAULT '',
                         target_value         TEXT NOT NULL DEFAULT '',
                         request_payload      TEXT NOT NULL DEFAULT '',
                         status               TEXT NOT NULL DEFAULT 'reserved',
                         error_message        TEXT NOT NULL DEFAULT '',
                         resolved_at_shim_seq INTEGER NOT NULL DEFAULT 0,
                         created_at           TEXT NOT NULL,
                         updated_at           TEXT NOT NULL,
                         PRIMARY KEY (op_id, sub_index)
                     );
                     INSERT INTO shim_control_operations
                     (op_id, sub_index, agent_id, shim_generation_id, shim_instance_id, rpc_key, rpc_id_num,
                      method, target_field, target_value, request_payload, status, error_message,
                      resolved_at_shim_seq, created_at, updated_at)
                     VALUES
                     ('op_old_inst', 0, 'ag_r41_03', 'g0', 'inst_0', 'n:3', 3, 'session/set_model', 'model', 'stale0', '{}', 'dispatched', '', 0, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z'),
                     ('op_rpc4', 0, 'ag_r41_03', 'g1', 'inst_1', 'n:4', 4, 'session/set_model', 'model', 'first41', '{}', 'dispatched', '', 0, '2026-01-01T00:00:01Z', '2026-01-01T00:00:01Z'),
                     ('op_rpc5', 0, 'ag_r41_03', 'g1', 'inst_1', 'n:5', 5, 'session/set_model', 'model', 'second41', '{}', 'dispatched', '', 0, '2026-01-01T00:00:02Z', '2026-01-01T00:00:02Z');",
                )
                .expect("downgrade schema");
            }
            // Upgrade via production `OrbitStore::open`!
            let store = OrbitStore::open(&db_case).expect("upgrade open");
            {
                let conn = rusqlite::Connection::open(&db_case).expect("check conn");
                let zero_cnt: i64 = conn
                    .query_row(
                        "SELECT COUNT(*) FROM shim_control_operations WHERE op_seq <= 0",
                        [],
                        |r| r.get(0),
                    )
                    .expect("cnt");
                assert_eq!(zero_cnt, 0, "R41-03: ZERO rows may retain op_seq <= 0");
            }
            if reverse_order {
                store
                    .settle_shim_control_op_item(
                        "ag_r41_03",
                        "g1",
                        "inst_1",
                        "n:5",
                        "applied",
                        "",
                        5,
                    )
                    .expect("settle 5");
                store
                    .settle_shim_control_op_item(
                        "ag_r41_03",
                        "g1",
                        "inst_1",
                        "n:4",
                        "applied",
                        "",
                        6,
                    )
                    .expect("settle 4");
            } else {
                store
                    .settle_shim_control_op_item(
                        "ag_r41_03",
                        "g1",
                        "inst_1",
                        "n:4",
                        "applied",
                        "",
                        5,
                    )
                    .expect("settle 4");
                store
                    .settle_shim_control_op_item(
                        "ag_r41_03",
                        "g1",
                        "inst_1",
                        "n:5",
                        "applied",
                        "",
                        6,
                    )
                    .expect("settle 5");
            }
            assert_eq!(
                store
                    .get_agent("ag_r41_03")
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("second41"),
                "R41-03 (reverse={reverse_order}): final model MUST be second41!"
            );
            // Delayed older-instance (`inst_0`, RPC 3) settles late -> MUST NOT regress `second41`!
            let old_out = store
                .settle_shim_control_op_item("ag_r41_03", "g0", "inst_0", "n:3", "applied", "", 3)
                .expect("settle old")
                .expect("some");
            assert!(!old_out.applied_to_agent);
            assert_eq!(
                store
                    .get_agent("ag_r41_03")
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("second41")
            );
            // R41-04: Unreclaimed settled tracking works and clears on mark_reclaimed!
            let unreclaimed = store
                .list_unreclaimed_settled_control_ops(Some("ag_r41_03"), Some("inst_1"))
                .expect("unreclaimed");
            assert_eq!(unreclaimed.len(), 2);
            let marked = store
                .mark_shim_control_responses_reclaimed(
                    "ag_r41_03",
                    "inst_1",
                    &["n:4".into(), "n:5".into()],
                )
                .expect("mark");
            assert_eq!(marked, 2);
            assert!(
                store
                    .list_unreclaimed_settled_control_ops(Some("ag_r41_03"), Some("inst_1"))
                    .expect("after")
                    .is_empty()
            );
        }

        // (2) R41-05: Sealed handoff detects 0-byte truncation, 1-line deletion, and missing
        // ledger with live .seal, while isolating new spill writes and reclaiming .seal cleanly!
        {
            let store = OrbitStore::open(&db).expect("open");
            let now = Utc::now();
            store
                .upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r41".into(),
                    title: "R41".into(),
                    cwd: "/tmp".into(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("ws");
            store
                .upsert_agent(
                    &AgentSummary {
                        agent_id: "ag_r41_05".into(),
                        workspace_id: "ws_r41".into(),
                        cwd: "/tmp".into(),
                        title: "R41".into(),
                        provider: ProviderKind::Acp,
                        acp_agent_id: None,
                        has_pending_async_work: false,
                        model: None,
                        effort: None,
                        fast_mode: false,
                        mode: SessionMode::Default,
                        status: AgentStatus::Idle,
                        parent_agent_id: None,
                        parent_host_id: None,
                        archived_at: None,
                        background: false,
                        auto_archive: false,
                        profile_id: None,
                        labels: HashMap::new(),
                        attention: AttentionState::None,
                        last_activity_at: Some(now),
                        last_human_prompt_at: None,
                        read_seq: 0,
                        is_pinned: false,
                        pinned_order: 0,
                        handle: None,
                        cluster_suggestion: None,
                        task_summary: None,
                        forked_from_agent_id: None,
                        forked_at_seq: None,
                        queued_prompts: Vec::new(),
                        latest_seq: 0,
                        timeline_epoch: 0,
                        created_at: now,
                        updated_at: now,
                    },
                    None,
                )
                .expect("ag");
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r41_05",
                    "g1",
                    "inst_1",
                    3,
                    Some("op_h1"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "m1",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("res1");
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r41_05",
                    "g1",
                    "inst_1",
                    4,
                    Some("op_h2"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_config_option",
                        target_field: "effort",
                        target_value: r#""high""#,
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_config_option"}"#,
                    }],
                )
                .expect("res2");
            let _ = store.claim_shim_control_op_item_for_dispatch("op_h1", 0, false);
            let _ = store.claim_shim_control_op_item_for_dispatch("op_h2", 0, false);
            store
                .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                    version: 1,
                    agent_id: "ag_r41_05".into(),
                    shim_generation_id: "g1".into(),
                    shim_instance_id: "inst_1".into(),
                    op_id: "op_h1".into(),
                    sub_index: 0,
                    rpc_key: "n:3".into(),
                    frame_seq: 3,
                    target_field: "model".into(),
                    target_value: "m1".into(),
                    status: "applied".into(),
                    error_message: String::new(),
                })
                .expect("persist h1");
            let primary = store.control_settlement_handoff_path().expect("primary");
            assert!(primary.exists());
            assert_eq!(
                std::fs::metadata(&primary).expect("m").permissions().mode() & 0o777,
                0o600
            );
            let orig_bytes = std::fs::read(&primary).expect("read");

            // Truncate existing primary to 0 bytes -> inspect MUST fail closed (had_io_error == true),
            // AND persisting h2 MUST spill to isolated file without touching primary!
            std::fs::write(&primary, b"").expect("trunc 0");
            assert!(
                store
                    .inspect_control_settlement_handoff(Some("ag_r41_05"))
                    .had_io_error
            );
            store
                .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                    version: 1,
                    agent_id: "ag_r41_05".into(),
                    shim_generation_id: "g1".into(),
                    shim_instance_id: "inst_1".into(),
                    op_id: "op_h2".into(),
                    sub_index: 0,
                    rpc_key: "n:4".into(),
                    frame_seq: 4,
                    target_field: "effort".into(),
                    target_value: r#""high""#.into(),
                    status: "applied".into(),
                    error_message: String::new(),
                })
                .expect("persist h2 spill");
            assert_eq!(std::fs::read(&primary).expect("still 0").len(), 0);
            let rep_trunc = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep trunc");
            assert!(rep_trunc.had_io_error);
            assert_eq!(rep_trunc.settled_count, 1, "spill h2 settles independently");
            assert_eq!(
                store
                    .get_shim_control_operation_by_op_id("op_h1")
                    .expect("h1")[0]
                    .status,
                "dispatched"
            );
            assert_eq!(
                store
                    .get_shim_control_operation_by_op_id("op_h2")
                    .expect("h2")[0]
                    .status,
                "applied"
            );

            // Restore original primary bytes -> replay settles h1 AND removes primary!
            std::fs::write(&primary, &orig_bytes).expect("restore");
            let rep_ok = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep ok");
            assert!(!rep_ok.had_io_error);
            assert_eq!(rep_ok.settled_count, 1);
            assert!(!primary.exists());
            assert_eq!(
                store
                    .get_shim_control_operation_by_op_id("op_h1")
                    .expect("h1")[0]
                    .status,
                "applied"
            );
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn r42_02_03_legacy_settled_upgrade_and_atomic_self_sealed_handoff() {
        use std::os::unix::fs::PermissionsExt as _;

        let dir = std::env::temp_dir().join(format!(
            "orbit_r42_store_{}_{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let now_ts = Utc::now();
        let seed_ws_and_agent = |store: &OrbitStore, aid: &str, model: Option<&str>| {
            store
                .upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r42".into(),
                    title: "R42".into(),
                    cwd: "/tmp".into(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now_ts,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("upsert ws");
            store
                .upsert_agent(
                    &AgentSummary {
                        agent_id: aid.into(),
                        workspace_id: "ws_r42".into(),
                        cwd: "/tmp".into(),
                        title: aid.into(),
                        provider: ProviderKind::Acp,
                        acp_agent_id: None,
                        has_pending_async_work: false,
                        model: model.map(ToOwned::to_owned),
                        effort: None,
                        fast_mode: false,
                        mode: SessionMode::Default,
                        status: AgentStatus::Idle,
                        parent_agent_id: None,
                        parent_host_id: None,
                        archived_at: None,
                        background: false,
                        auto_archive: false,
                        profile_id: None,
                        labels: HashMap::new(),
                        attention: AttentionState::None,
                        last_activity_at: Some(now_ts),
                        last_human_prompt_at: None,
                        read_seq: 0,
                        is_pinned: false,
                        pinned_order: 0,
                        handle: None,
                        cluster_suggestion: None,
                        task_summary: None,
                        forked_from_agent_id: None,
                        forked_at_seq: None,
                        queued_prompts: Vec::new(),
                        latest_seq: 0,
                        timeline_epoch: 0,
                        created_at: now_ts,
                        updated_at: now_ts,
                    },
                    None,
                )
                .expect("upsert ag");
        };

        // (1) R42-02 exact scenario: two legacy `op_seq = 0` rows (RPC 4 `first41` already
        // settled via production `settle_shim_control_op_item` producing `model.version = 1`,
        // RPC 5 `second41` still `dispatched`) -> reopen MUST map `model.version` to `1` (NOT 3)
        // so RPC 5 (`op_seq = 2`) updates `agents.model` to `second41`!
        {
            let db = dir.join("r42_02_exact.db");
            {
                let store = OrbitStore::open(&db).expect("open 1");
                seed_ws_and_agent(&store, "ag_r42_02", Some("init42"));
                store
                    .reserve_and_persist_control_op_batch_with_payloads(
                        "ag_r42_02",
                        "g1",
                        "inst_1",
                        4,
                        Some("op_r42_4"),
                        &[ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: "first41",
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                        }],
                    )
                    .expect("res4");
                store
                    .reserve_and_persist_control_op_batch_with_payloads(
                        "ag_r42_02",
                        "g1",
                        "inst_1",
                        5,
                        Some("op_r42_5"),
                        &[ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: "second41",
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                        }],
                    )
                    .expect("res5");
                let _ = store.claim_shim_control_op_item_for_dispatch("op_r42_4", 0, false);
                let _ = store.claim_shim_control_op_item_for_dispatch("op_r42_5", 0, false);
                // Reset both rows to pre-R40 `op_seq = 0`, clear `agent_field_versions` and
                // `host_kv` counter, then settle RPC 4 through production `settle_shim_control_op_item`
                // (leaving `source_op_id = ''` to simulate a pre-R42 binary)!
                {
                    let conn = rusqlite::Connection::open(&db).expect("raw");
                    conn.execute_batch(
                        "UPDATE shim_control_operations SET op_seq = 0;
                         DELETE FROM agent_field_versions;
                         DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
                    )
                    .expect("reset legacy");
                }
                let out4 = store
                    .settle_shim_control_op_item(
                        "ag_r42_02",
                        "g1",
                        "inst_1",
                        "n:4",
                        "applied",
                        "",
                        10,
                    )
                    .expect("settle4")
                    .expect("some4");
                assert!(out4.applied_to_agent);
                // Clear `source_op_id` to prove pre-R42 upgraded DBs without `source_op_id` work!
                {
                    let conn = rusqlite::Connection::open(&db).expect("raw2");
                    conn.execute(
                        "UPDATE agent_field_versions SET source_op_id = '' WHERE agent_id = 'ag_r42_02'",
                        [],
                    )
                    .expect("clear src");
                }
            }
            let store2 = OrbitStore::open(&db).expect("reopen upgrade");
            // Verify migrated `op_seq` are 1, 2 and `agent_field_versions.version` is 1 (NOT 3)!
            {
                let conn = rusqlite::Connection::open(&db).expect("raw3");
                let ver: i64 = conn
                    .query_row(
                        "SELECT version FROM agent_field_versions WHERE agent_id = 'ag_r42_02' AND field = 'model'",
                        [],
                        |r| r.get(0),
                    )
                    .expect("ver");
                assert_eq!(
                    ver, 1,
                    "R42-02: legacy settled RPC 4 version must map to 1, not 3"
                );
            }
            let out5 = store2
                .settle_shim_control_op_item("ag_r42_02", "g1", "inst_1", "n:5", "applied", "", 11)
                .expect("settle5")
                .expect("some5");
            assert!(
                out5.applied_to_agent,
                "R42-02: in-flight RPC 5 (op_seq=2) MUST commit after upgrade"
            );
            assert_eq!(
                store2
                    .get_agent("ag_r42_02")
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("second41")
            );
        }

        // (2) R42-02 guard: a genuinely newer local write AFTER legacy RPC 4 settled MUST NOT be
        // overwritten by in-flight legacy RPC 5 after upgrade!
        {
            let db = dir.join("r42_02_local_newer.db");
            {
                let store = OrbitStore::open(&db).expect("open");
                seed_ws_and_agent(&store, "ag_r42_loc", Some("init42"));
                store
                    .reserve_and_persist_control_op_batch_with_payloads(
                        "ag_r42_loc",
                        "g1",
                        "inst_1",
                        4,
                        Some("op_loc_4"),
                        &[ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: "first41",
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                        }],
                    )
                    .expect("res4");
                store
                    .reserve_and_persist_control_op_batch_with_payloads(
                        "ag_r42_loc",
                        "g1",
                        "inst_1",
                        5,
                        Some("op_loc_5"),
                        &[ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: "second41",
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                        }],
                    )
                    .expect("res5");
                let _ = store.claim_shim_control_op_item_for_dispatch("op_loc_4", 0, false);
                let _ = store.claim_shim_control_op_item_for_dispatch("op_loc_5", 0, false);
                {
                    let conn = rusqlite::Connection::open(&db).expect("raw");
                    conn.execute_batch(
                        "UPDATE shim_control_operations SET op_seq = 0;
                         DELETE FROM agent_field_versions;
                         DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
                    )
                    .expect("reset");
                }
                let _ = store
                    .settle_shim_control_op_item(
                        "ag_r42_loc",
                        "g1",
                        "inst_1",
                        "n:4",
                        "applied",
                        "",
                        10,
                    )
                    .expect("s4");
                // Genuine newer local write AFTER RPC 4 settled!
                store
                    .update_agent_model("ag_r42_loc", Some("local_newer"), None)
                    .expect("local write");
            }
            let store2 = OrbitStore::open(&db).expect("reopen");
            let out5 = store2
                .settle_shim_control_op_item("ag_r42_loc", "g1", "inst_1", "n:5", "applied", "", 11)
                .expect("s5")
                .expect("some5");
            assert!(
                !out5.applied_to_agent,
                "R42-02: genuinely newer local write MUST stay protected from older legacy RPC 5"
            );
            assert_eq!(
                store2
                    .get_agent("ag_r42_loc")
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("local_newer")
            );
        }

        // (3) R42-03: Single-file atomic self-sealed DB handoff — partial replay (2 -> 1) failing
        // on filesystem error MUST leave original 2-record self-sealed file 100% intact so next
        // replay settles everything cleanly with 0 bytes left on disk!
        {
            let sub = dir.join("r42_03_handoff");
            std::fs::create_dir_all(&sub).expect("mkdir sub");
            let db = sub.join("r42_03.db");
            let store = OrbitStore::open(&db).expect("open");
            seed_ws_and_agent(&store, "ag_r42_03", None);
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r42_03",
                    "g1",
                    "inst_1",
                    4,
                    Some("op_h42_1"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "m42_a",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("r1");
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r42_03",
                    "g1",
                    "inst_1",
                    5,
                    Some("op_h42_2"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "m42_b",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("r2");
            let _ = store.claim_shim_control_op_item_for_dispatch("op_h42_1", 0, false);
            let _ = store.claim_shim_control_op_item_for_dispatch("op_h42_2", 0, false);
            store
                .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                    version: 1,
                    agent_id: "ag_r42_03".into(),
                    shim_generation_id: "g1".into(),
                    shim_instance_id: "inst_1".into(),
                    op_id: "op_h42_1".into(),
                    sub_index: 0,
                    rpc_key: "n:4".into(),
                    frame_seq: 4,
                    target_field: "model".into(),
                    target_value: "m42_a".into(),
                    status: "applied".into(),
                    error_message: String::new(),
                })
                .expect("p1");
            store
                .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                    version: 1,
                    agent_id: "ag_r42_03".into(),
                    shim_generation_id: "g1".into(),
                    shim_instance_id: "inst_1".into(),
                    op_id: "op_h42_2".into(),
                    sub_index: 0,
                    rpc_key: "n:5".into(),
                    frame_seq: 5,
                    target_field: "model".into(),
                    target_value: "m42_b".into(),
                    status: "applied".into(),
                    error_message: String::new(),
                })
                .expect("p2");
            let primary = store.control_settlement_handoff_path().expect("primary");
            let orig_bytes = std::fs::read(&primary).expect("orig");
            let orig_lines: Vec<&str> = std::str::from_utf8(&orig_bytes)
                .expect("utf8")
                .lines()
                .collect();
            assert_eq!(orig_lines.len(), 3, "2 records + 1 trailing self-seal");

            // Check strict tamper rejection: drop 1 record OR drop seal -> had_io_error == true!
            let dropped_rec = format!("{}\n{}\n", orig_lines[0], orig_lines[2]);
            std::fs::write(&primary, dropped_rec.as_bytes()).expect("drop rec");
            assert!(
                store
                    .inspect_control_settlement_handoff(Some("ag_r42_03"))
                    .had_io_error
            );
            let missing_seal = format!("{}\n{}\n", orig_lines[0], orig_lines[1]);
            std::fs::write(&primary, missing_seal.as_bytes()).expect("drop seal");
            assert!(
                store
                    .inspect_control_settlement_handoff(Some("ag_r42_03"))
                    .had_io_error
            );
            std::fs::write(&primary, &orig_bytes).expect("restore");

            // Block RPC 5 in SQLite AND make parent dir read-only so partial rewrite (2 -> 1)
            // fails at filesystem layer!
            {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                conn.execute_batch(
                    "CREATE TRIGGER reject_r42_03_rpc5 BEFORE UPDATE ON shim_control_operations
                     WHEN NEW.op_id = 'op_h42_2' AND NEW.status = 'applied'
                     BEGIN
                         SELECT RAISE(ABORT, 'block-rpc5');
                     END;",
                )
                .expect("trig");
            }
            std::fs::set_permissions(&sub, std::fs::Permissions::from_mode(0o500))
                .expect("chmod 500");
            let rep_fail = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep fail");
            assert!(
                rep_fail.had_io_error,
                "R42-03: read-only dir during partial prune must report had_io_error"
            );
            assert_eq!(rep_fail.settled_count, 1, "RPC 4 settled to SQLite");
            std::fs::set_permissions(&sub, std::fs::Permissions::from_mode(0o700))
                .expect("chmod 700");
            assert_eq!(
                std::fs::read(&primary).expect("intact"),
                orig_bytes,
                "R42-03: failed partial rewrite MUST leave original 2-record self-sealed file 100% intact!"
            );

            // Drop trigger & reopen -> next replay MUST read cleanly, settle RPC 5, and delete file!
            {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                conn.execute("DROP TRIGGER reject_r42_03_rpc5;", [])
                    .expect("drop trig");
            }
            drop(store);
            let store2 = OrbitStore::open(&db).expect("reopen 2");
            let rep_recover = store2
                .replay_control_settlement_handoff_report(None)
                .expect("rep recover");
            assert!(!rep_recover.had_io_error);
            assert_eq!(
                rep_recover.settled_count, 2,
                "R42-03: intact 2-record self-sealed handoff replays both records idempotently and clears file"
            );
            assert!(!primary.exists());
            assert_eq!(
                store2
                    .get_agent("ag_r42_03")
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("m42_b")
            );
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn r43_01_02_same_value_reselect_replay_and_legacy_seal_handoff_migration() {
        use std::os::unix::fs::PermissionsExt as _;

        let dir = std::env::temp_dir().join(format!(
            "orbit_r43_store_{}_{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let now_ts = Utc::now();
        let seed_ws_and_agent = |store: &OrbitStore, aid: &str, model: Option<&str>| {
            store
                .upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r43".into(),
                    title: "R43".into(),
                    cwd: "/tmp".into(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now_ts,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("upsert ws");
            store
                .upsert_agent(
                    &AgentSummary {
                        agent_id: aid.into(),
                        workspace_id: "ws_r43".into(),
                        cwd: "/tmp".into(),
                        title: aid.into(),
                        provider: ProviderKind::Acp,
                        acp_agent_id: None,
                        has_pending_async_work: false,
                        model: model.map(ToOwned::to_owned),
                        effort: None,
                        fast_mode: false,
                        mode: SessionMode::Default,
                        status: AgentStatus::Idle,
                        parent_agent_id: None,
                        parent_host_id: None,
                        archived_at: None,
                        background: false,
                        auto_archive: false,
                        profile_id: None,
                        labels: HashMap::new(),
                        attention: AttentionState::None,
                        last_activity_at: Some(now_ts),
                        last_human_prompt_at: None,
                        read_seq: 0,
                        is_pinned: false,
                        pinned_order: 0,
                        handle: None,
                        cluster_suggestion: None,
                        task_summary: None,
                        forked_from_agent_id: None,
                        forked_at_seq: None,
                        queued_prompts: Vec::new(),
                        latest_seq: 0,
                        timeline_epoch: 0,
                        created_at: now_ts,
                        updated_at: now_ts,
                    },
                    None,
                )
                .expect("upsert ag");
        };

        // (1) R43-01: Legacy `op_seq = 0` RPC 4 (`first41`) settled -> local `different-local43`
        // (ver=2) -> local re-select `first41` (ver=3) -> idempotent handoff replay of RPC 4 MUST
        // NOT refresh RPC 4's `updated_at`; AND even if a pre-upgrade binary had already bumped
        // `updated_at`, stripping `source_op_id` and upgrading MUST map `model.version` 3 -> 5
        // (NOT 1!) so RPC 5 does NOT overwrite the user's local `first41` choice!
        for simulate_pre_upgrade_ts_bump in [false, true] {
            let db = dir.join(format!("r43_01_bump_{simulate_pre_upgrade_ts_bump}.db"));
            {
                let store = OrbitStore::open(&db).expect("open 1");
                seed_ws_and_agent(&store, "ag_r43_01", Some("init43"));
                store
                    .reserve_and_persist_control_op_batch_with_payloads(
                        "ag_r43_01",
                        "g1",
                        "inst_1",
                        4,
                        Some("op_r43_4"),
                        &[ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: "first41",
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                        }],
                    )
                    .expect("res4");
                store
                    .reserve_and_persist_control_op_batch_with_payloads(
                        "ag_r43_01",
                        "g1",
                        "inst_1",
                        5,
                        Some("op_r43_5"),
                        &[ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: "second41",
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                        }],
                    )
                    .expect("res5");
                let _ = store.claim_shim_control_op_item_for_dispatch("op_r43_4", 0, false);
                let _ = store.claim_shim_control_op_item_for_dispatch("op_r43_5", 0, false);
                {
                    let conn = rusqlite::Connection::open(&db).expect("raw");
                    conn.execute_batch(
                        "UPDATE shim_control_operations SET op_seq = 0;
                         DELETE FROM agent_field_versions;
                         DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
                    )
                    .expect("reset legacy");
                }
                let out4 = store
                    .settle_shim_control_op_item(
                        "ag_r43_01",
                        "g1",
                        "inst_1",
                        "n:4",
                        "applied",
                        "",
                        10,
                    )
                    .expect("settle4")
                    .expect("some4");
                assert!(out4.applied_to_agent);
                let first_settled_ts: String = {
                    let conn = rusqlite::Connection::open(&db).expect("raw");
                    conn.query_row(
                        "SELECT updated_at FROM shim_control_operations WHERE op_id = 'op_r43_4'",
                        [],
                        |r| r.get(0),
                    )
                    .expect("ts")
                };

                // Local overwrite to different value (ver=2), then explicit local re-select back to `first41` (ver=3)!
                store
                    .update_agent_model("ag_r43_01", Some("different-local43"), None)
                    .expect("local diff");
                store
                    .update_agent_model("ag_r43_01", Some("first41"), None)
                    .expect("local reselect");

                // Replay RPC 4 receipt via durable handoff -> Defense 1 MUST keep `updated_at` immutable!
                std::thread::sleep(std::time::Duration::from_millis(5));
                store
                    .persist_control_settlement_handoff(&DurableControlSettlementRecord {
                        version: 1,
                        agent_id: "ag_r43_01".into(),
                        shim_generation_id: "g1".into(),
                        shim_instance_id: "inst_1".into(),
                        op_id: "op_r43_4".into(),
                        sub_index: 0,
                        rpc_key: "n:4".into(),
                        frame_seq: 10,
                        target_field: "model".into(),
                        target_value: "first41".into(),
                        status: "applied".into(),
                        error_message: String::new(),
                    })
                    .expect("handoff rpc4");
                let rep = store
                    .replay_control_settlement_handoff_report(None)
                    .expect("replay rpc4");
                assert!(!rep.had_io_error);
                {
                    let conn = rusqlite::Connection::open(&db).expect("raw");
                    let after_replay_ts: String = conn
                        .query_row(
                            "SELECT updated_at FROM shim_control_operations WHERE op_id = 'op_r43_4'",
                            [],
                            |r| r.get(0),
                        )
                        .expect("ts2");
                    assert_eq!(
                        after_replay_ts, first_settled_ts,
                        "R43-01 Defense 1: idempotent replay MUST NOT refresh terminal op updated_at!"
                    );
                    if simulate_pre_upgrade_ts_bump {
                        // Simulate an older pre-R43 binary that ALREADY bumped updated_at before upgrade!
                        let future_ts = (Utc::now() + chrono::Duration::seconds(60)).to_rfc3339();
                        conn.execute(
                            "UPDATE shim_control_operations SET updated_at = ?1 WHERE op_id = 'op_r43_4'",
                            params![future_ts],
                        )
                        .expect("bump ts");
                    }
                    // Strip `source_op_id` column to exact pre-R42 schema!
                    conn.execute_batch(
                        "CREATE TABLE agent_field_versions_old (
                             agent_id TEXT NOT NULL,
                             field TEXT NOT NULL,
                             version INTEGER NOT NULL DEFAULT 0,
                             updated_at TEXT NOT NULL,
                             PRIMARY KEY (agent_id, field)
                         );
                         INSERT INTO agent_field_versions_old (agent_id, field, version, updated_at)
                             SELECT agent_id, field, version, updated_at FROM agent_field_versions;
                         DROP TABLE agent_field_versions;
                         ALTER TABLE agent_field_versions_old RENAME TO agent_field_versions;",
                    )
                    .expect("strip source_op_id");
                }
            }
            let store2 = OrbitStore::open(&db).expect("reopen upgrade");
            {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                let ver: i64 = conn
                    .query_row(
                        "SELECT version FROM agent_field_versions WHERE agent_id = 'ag_r43_01' AND field = 'model'",
                        [],
                        |r| r.get(0),
                    )
                    .expect("ver");
                assert_eq!(
                    ver, 5,
                    "R43-01 (bump={simulate_pre_upgrade_ts_bump}): ver=3 must shift to 5 (3+2), NOT 1!"
                );
            }
            let out5 = store2
                .settle_shim_control_op_item("ag_r43_01", "g1", "inst_1", "n:5", "applied", "", 11)
                .expect("settle5")
                .expect("some5");
            assert!(
                !out5.applied_to_agent,
                "R43-01: RPC 5 must NOT overwrite local same-value re-selection first41!"
            );
            assert_eq!(
                store2
                    .get_agent("ag_r43_01")
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("first41")
            );
        }

        // (2) R43-02: Legacy Round 42 `(raw JSONL + 0600 .seal)` DB handoff pairs:
        // (a) orphaned `.seal` fails closed; restoring data migrates atomically & settles both;
        // (b) tampered `.seal` / mismatched DB instance binding fails closed!
        {
            let db = dir.join("r43_02_handoff.db");
            let store = OrbitStore::open(&db).expect("open");
            seed_ws_and_agent(&store, "ag_r43_02", None);
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r43_02",
                    "g1",
                    "inst_43",
                    4,
                    Some("op_h43_1"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "m43_first",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("r1");
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    "ag_r43_02",
                    "g1",
                    "inst_43",
                    5,
                    Some("op_h43_2"),
                    &[ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "m43_second",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    }],
                )
                .expect("r2");
            let _ = store.claim_shim_control_op_item_for_dispatch("op_h43_1", 0, false);
            let _ = store.claim_shim_control_op_item_for_dispatch("op_h43_2", 0, false);

            let primary = store.control_settlement_handoff_path().expect("primary");
            let seal_path = OrbitStore::legacy_control_settlement_seal_path(&primary);
            let recs = vec![
                DurableControlSettlementRecord {
                    version: 1,
                    agent_id: "ag_r43_02".into(),
                    shim_generation_id: "g1".into(),
                    shim_instance_id: "inst_43".into(),
                    op_id: "op_h43_1".into(),
                    sub_index: 0,
                    rpc_key: "n:4".into(),
                    frame_seq: 4,
                    target_field: "model".into(),
                    target_value: "m43_first".into(),
                    status: "applied".into(),
                    error_message: String::new(),
                },
                DurableControlSettlementRecord {
                    version: 1,
                    agent_id: "ag_r43_02".into(),
                    shim_generation_id: "g1".into(),
                    shim_instance_id: "inst_43".into(),
                    op_id: "op_h43_2".into(),
                    sub_index: 0,
                    rpc_key: "n:5".into(),
                    frame_seq: 5,
                    target_field: "model".into(),
                    target_value: "m43_second".into(),
                    status: "applied".into(),
                    error_message: String::new(),
                },
            ];
            let mut raw = String::new();
            for r in &recs {
                raw.push_str(&serde_json::to_string(r).expect("ser"));
                raw.push('\n');
            }
            let seal_json = serde_json::json!({
                "version": 1,
                "record_count": recs.len() as u64,
                "byte_len": raw.len() as u64,
                "sha256": OrbitStore::sha256_hex_handoff(raw.as_bytes()),
            })
            .to_string();

            // First test orphaned `.seal` ONLY (no data file) -> MUST fail closed!
            std::fs::write(&seal_path, format!("{seal_json}\n")).expect("write orphan seal");
            std::fs::set_permissions(&seal_path, std::fs::Permissions::from_mode(0o600))
                .expect("chmod 600");
            assert!(
                store
                    .inspect_control_settlement_handoff(Some("ag_r43_02"))
                    .had_io_error,
                "R43-02: orphaned legacy .seal MUST report had_io_error"
            );
            let rep_orphan = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep orphan");
            assert!(rep_orphan.had_io_error && rep_orphan.settled_count == 0);
            assert!(seal_path.exists());

            // Next test mismatched DB instance binding -> MUST fail closed!
            let bad_rec = DurableControlSettlementRecord {
                shim_instance_id: "inst_WRONG".into(),
                ..recs[0].clone()
            };
            let bad_raw = format!("{}\n", serde_json::to_string(&bad_rec).expect("ser bad"));
            let bad_seal = serde_json::json!({
                "version": 1,
                "record_count": 1,
                "byte_len": bad_raw.len() as u64,
                "sha256": OrbitStore::sha256_hex_handoff(bad_raw.as_bytes()),
            })
            .to_string();
            std::fs::write(&primary, bad_raw.as_bytes()).expect("write bad");
            std::fs::write(&seal_path, format!("{bad_seal}\n")).expect("write bad seal");
            let rep_bad = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep bad");
            assert!(
                rep_bad.had_io_error && rep_bad.settled_count == 0,
                "R43-02: mismatched DB op/instance binding must fail closed"
            );

            // Restore exact valid legacy pair -> atomically migrates, settles BOTH, deletes BOTH!
            std::fs::write(&primary, raw.as_bytes()).expect("write valid raw");
            std::fs::write(&seal_path, format!("{seal_json}\n")).expect("write valid seal");
            let rep_ok = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep ok");
            assert!(!rep_ok.had_io_error);
            assert_eq!(rep_ok.settled_count, 2);
            assert!(!primary.exists() && !seal_path.exists());
            assert_eq!(
                store
                    .get_agent("ag_r43_02")
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("m43_second")
            );
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn r44_01_02_03_04_monotonic_ts_six_tuple_prefix_count_and_seal_first_cleanup() {
        use std::os::unix::fs::PermissionsExt as _;

        #[cfg(target_os = "macos")]
        struct UchgGuard(std::path::PathBuf);
        #[cfg(target_os = "macos")]
        impl Drop for UchgGuard {
            fn drop(&mut self) {
                let _ = std::process::Command::new("chflags")
                    .args(["nouchg", &self.0.to_string_lossy()])
                    .status();
            }
        }

        let dir = std::env::temp_dir().join(format!(
            "orbit_r44_store_{}_{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let now_ts = Utc::now();
        let seed_ws_and_agent = |store: &OrbitStore, aid: &str, model: Option<&str>| {
            store
                .upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r44".into(),
                    title: "R44".into(),
                    cwd: "/tmp".into(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now_ts,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("ws");
            store
                .upsert_agent(
                    &AgentSummary {
                        agent_id: aid.into(),
                        workspace_id: "ws_r44".into(),
                        cwd: "/tmp".into(),
                        title: aid.into(),
                        provider: ProviderKind::Acp,
                        acp_agent_id: None,
                        has_pending_async_work: false,
                        model: model.map(ToOwned::to_owned),
                        effort: None,
                        fast_mode: false,
                        mode: SessionMode::Default,
                        status: AgentStatus::Idle,
                        parent_agent_id: None,
                        parent_host_id: None,
                        archived_at: None,
                        background: false,
                        auto_archive: false,
                        profile_id: None,
                        labels: HashMap::new(),
                        attention: AttentionState::None,
                        last_activity_at: Some(now_ts),
                        last_human_prompt_at: None,
                        read_seq: 0,
                        is_pinned: false,
                        pinned_order: 0,
                        handle: None,
                        cluster_suggestion: None,
                        task_summary: None,
                        forked_from_agent_id: None,
                        forked_at_seq: None,
                        queued_prompts: Vec::new(),
                        latest_seq: 0,
                        timeline_epoch: 0,
                        created_at: now_ts,
                        updated_at: now_ts,
                    },
                    None,
                )
                .expect("ag");
        };

        // (1) R44-01: Local `mode = Plan` takes global version 1 -> RPC 4 settles `model = first41`
        // (global version 2) -> strip `source_op_id` (pre-R42 schema) -> reopen MUST map `model`
        // version to 1 (NOT 4!) while keeping `mode` version at 3 -> RPC 5 updates `model = second41`!
        {
            let db = dir.join("r44_01_mode_then_model.db");
            {
                let store = OrbitStore::open(&db).expect("open 1");
                seed_ws_and_agent(&store, "ag_r44_01", Some("init44"));
                store
                    .reserve_and_persist_control_op_batch_with_payloads(
                        "ag_r44_01",
                        "g1",
                        "inst_1",
                        4,
                        Some("op_r44_4"),
                        &[ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: "first41",
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                        }],
                    )
                    .expect("res4");
                store
                    .reserve_and_persist_control_op_batch_with_payloads(
                        "ag_r44_01",
                        "g1",
                        "inst_1",
                        5,
                        Some("op_r44_5"),
                        &[ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: "second41",
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                        }],
                    )
                    .expect("res5");
                let _ = store.claim_shim_control_op_item_for_dispatch("op_r44_4", 0, false);
                let _ = store.claim_shim_control_op_item_for_dispatch("op_r44_5", 0, false);
                {
                    let conn = rusqlite::Connection::open(&db).expect("raw");
                    conn.execute_batch(
                        "UPDATE shim_control_operations SET op_seq = 0;
                         DELETE FROM agent_field_versions;
                         DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
                    )
                    .expect("reset");
                }
                // Unrelated local `mode = Plan` takes global version 1!
                store
                    .update_agent_mode("ag_r44_01", &SessionMode::Plan)
                    .expect("local mode plan");
                // RPC 4 settles `model = first41` taking global version 2!
                let out4 = store
                    .settle_shim_control_op_item(
                        "ag_r44_01",
                        "g1",
                        "inst_1",
                        "n:4",
                        "applied",
                        "",
                        10,
                    )
                    .expect("settle4")
                    .expect("some4");
                assert!(out4.applied_to_agent);
                {
                    let conn = rusqlite::Connection::open(&db).expect("raw");
                    let model_ver_before: i64 = conn
                        .query_row(
                            "SELECT version FROM agent_field_versions WHERE agent_id = 'ag_r44_01' AND field = 'model'",
                            [],
                            |r| r.get(0),
                        )
                        .expect("mv");
                    assert_eq!(model_ver_before, 2);
                    // Strip `source_op_id` column to exact pre-R42 schema!
                    conn.execute_batch(
                        "CREATE TABLE agent_field_versions_old (
                             agent_id TEXT NOT NULL,
                             field TEXT NOT NULL,
                             version INTEGER NOT NULL DEFAULT 0,
                             updated_at TEXT NOT NULL,
                             PRIMARY KEY (agent_id, field)
                         );
                         INSERT INTO agent_field_versions_old (agent_id, field, version, updated_at)
                             SELECT agent_id, field, version, updated_at FROM agent_field_versions;
                         DROP TABLE agent_field_versions;
                         ALTER TABLE agent_field_versions_old RENAME TO agent_field_versions;",
                    )
                    .expect("strip source_op_id");
                }
            }
            let store2 = OrbitStore::open(&db).expect("upgrade open");
            {
                let conn = rusqlite::Connection::open(&db).expect("raw");
                let model_ver: i64 = conn
                    .query_row(
                        "SELECT version FROM agent_field_versions WHERE agent_id = 'ag_r44_01' AND field = 'model'",
                        [],
                        |r| r.get(0),
                    )
                    .expect("mv2");
                let mode_ver: i64 = conn
                    .query_row(
                        "SELECT version FROM agent_field_versions WHERE agent_id = 'ag_r44_01' AND field = 'mode'",
                        [],
                        |r| r.get(0),
                    )
                    .expect("modev2");
                assert_eq!(
                    model_ver, 1,
                    "R44-01: unrelated mode write MUST NOT shift model version 2 -> 4!"
                );
                assert_eq!(mode_ver, 3, "R44-01: local mode write must shift 1 -> 3");
            }
            let out5 = store2
                .settle_shim_control_op_item("ag_r44_01", "g1", "inst_1", "n:5", "applied", "", 11)
                .expect("settle5")
                .expect("some5");
            assert!(
                out5.applied_to_agent,
                "R44-01: RPC 5 MUST update agents.model"
            );
            let ag = store2.get_agent("ag_r44_01").expect("g").expect("a");
            assert_eq!(ag.model.as_deref(), Some("second41"));
            assert_eq!(ag.mode, SessionMode::Plan);
        }

        // (2) R44-02 + R44-03 + R44-04 on DB handoff:
        {
            let db = dir.join("r44_02_03_04_handoff.db");
            let store = OrbitStore::open(&db).expect("open");
            seed_ws_and_agent(&store, "ag_r44_h", None);
            for (idx, (op_id, rpc_num, val)) in [
                ("op_h44_1", 4_i64, "m44_1"),
                ("op_h44_2", 5_i64, "m44_2"),
                ("op_h44_3", 6_i64, "m44_3"),
            ]
            .into_iter()
            .enumerate()
            {
                let _ = idx;
                store
                    .reserve_and_persist_control_op_batch_with_payloads(
                        "ag_r44_h",
                        "g1",
                        "inst_44",
                        rpc_num,
                        Some(op_id),
                        &[ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: val,
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                        }],
                    )
                    .expect("res");
                let _ = store.claim_shim_control_op_item_for_dispatch(op_id, 0, false);
            }

            let primary = store.control_settlement_handoff_path().expect("primary");
            let seal_path = OrbitStore::legacy_control_settlement_seal_path(&primary);
            let make_rec = |op_id: &str, sub_index: i64, rk: &str, seq: u64, val: &str| {
                DurableControlSettlementRecord {
                    version: 1,
                    agent_id: "ag_r44_h".into(),
                    shim_generation_id: "g1".into(),
                    shim_instance_id: "inst_44".into(),
                    op_id: op_id.into(),
                    sub_index,
                    rpc_key: rk.into(),
                    frame_seq: seq,
                    target_field: "model".into(),
                    target_value: val.into(),
                    status: "applied".into(),
                    error_message: String::new(),
                }
            };
            let write_legacy = |recs: &[DurableControlSettlementRecord],
                                seal_count: u64,
                                prefix_len: Option<usize>| {
                let mut raw = String::new();
                for r in recs {
                    raw.push_str(&serde_json::to_string(r).expect("ser"));
                    raw.push('\n');
                }
                let pfx = &raw.as_bytes()[..prefix_len.unwrap_or(raw.len())];
                let seal_json = serde_json::json!({
                    "version": 1,
                    "record_count": seal_count,
                    "byte_len": pfx.len() as u64,
                    "sha256": OrbitStore::sha256_hex_handoff(pfx),
                })
                .to_string();
                std::fs::write(&primary, raw.as_bytes()).expect("w raw");
                std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o600))
                    .expect("c600");
                std::fs::write(&seal_path, format!("{seal_json}\n")).expect("w seal");
                std::fs::set_permissions(&seal_path, std::fs::Permissions::from_mode(0o600))
                    .expect("c600s");
                raw.into_bytes()
            };

            // R44-02a: Legacy pair with non-existent `sub_index = 99` MUST fail closed with 0
            // settled & 0 migration!
            let bad_sub = vec![
                make_rec("op_h44_1", 99, "n:4", 4, "m44_1"),
                make_rec("op_h44_2", 0, "n:5", 5, "m44_2"),
            ];
            let bad_sub_bytes = write_legacy(&bad_sub, 2, None);
            let rep_sub = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep sub");
            assert!(
                rep_sub.had_io_error && rep_sub.settled_count == 0,
                "R44-02: nonexistent sub_index in legacy handoff MUST fail closed"
            );
            assert_eq!(std::fs::read(&primary).expect("raw"), bad_sub_bytes);
            assert!(seal_path.exists());
            assert_eq!(
                store
                    .get_shim_control_operation_by_op_id("op_h44_1")
                    .expect("o1")[0]
                    .status,
                "dispatched"
            );
            assert_eq!(
                store
                    .get_shim_control_operation_by_op_id("op_h44_2")
                    .expect("o2")[0]
                    .status,
                "dispatched"
            );

            // R44-02b: Current self-sealed handoff with nonexistent `sub_index = 99` OR crossed
            // `op_id` MUST ALSO fail closed with 0 settled!
            let _ = std::fs::remove_file(&seal_path);
            OrbitStore::write_control_handoff_records_unlocked(&primary, &bad_sub)
                .expect("write self-sealed bad sub");
            let rep_cur_bad = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep cur bad");
            assert!(
                rep_cur_bad.had_io_error && rep_cur_bad.settled_count == 0,
                "R44-02: nonexistent sub_index in current self-sealed handoff MUST fail closed"
            );
            assert_eq!(
                store
                    .get_shim_control_operation_by_op_id("op_h44_1")
                    .expect("o1")[0]
                    .status,
                "dispatched"
            );
            assert!(
                store
                    .settle_shim_control_op_item_verified(
                        "op_h44_2", 0, "ag_r44_h", "g1", "inst_44", "n:4", "applied", "", 4
                    )
                    .expect("verified mismatch")
                    .is_none(),
                "R44-02: verified settle MUST return None on crossed op_id/rpc_key"
            );
            let _ = std::fs::remove_file(&primary);

            // R44-03: 3-record legacy handoff with seal hashing exact 2-record prefix but
            // `record_count = 1` MUST fail closed!
            let three_h = vec![
                make_rec("op_h44_1", 0, "n:4", 4, "m44_1"),
                make_rec("op_h44_2", 0, "n:5", 5, "m44_2"),
                make_rec("op_h44_3", 0, "n:6", 6, "m44_3"),
            ];
            let pfx2_len = format!(
                "{}\n{}\n",
                serde_json::to_string(&three_h[0]).expect("s0"),
                serde_json::to_string(&three_h[1]).expect("s1")
            )
            .len();
            let raw3 = write_legacy(&three_h, 1, Some(pfx2_len));
            let rep_fa_bad = store
                .replay_control_settlement_handoff_report(None)
                .expect("rep fa bad");
            assert!(
                rep_fa_bad.had_io_error && rep_fa_bad.settled_count == 0,
                "R44-03: tampered forward-append prefix count MUST fail closed"
            );
            assert_eq!(std::fs::read(&primary).expect("raw3"), raw3);
            assert!(seal_path.exists());

            // R44-04 (macOS `chflags uchg`): lock `.seal` for 2-record legacy handoff (leaving
            // op_h44_3 unanswered) -> TWO replay attempts MUST keep self-sealed `primary` AND
            // `.seal` intact; after unlock, replay settles op1/op2, deletes BOTH files, and dead
            // cleanup converges op3 -> `write_failed`!
            #[cfg(target_os = "macos")]
            {
                let two_h = &three_h[..2];
                write_legacy(two_h, 2, None);
                let st_lock = std::process::Command::new("chflags")
                    .args(["uchg", &seal_path.to_string_lossy()])
                    .status()
                    .expect("chflags uchg");
                assert!(st_lock.success());
                let guard = UchgGuard(seal_path.clone());

                let rep_l1 = store
                    .replay_control_settlement_handoff_report(None)
                    .expect("rep l1");
                assert!(rep_l1.had_io_error && rep_l1.settled_count == 0);
                assert!(primary.exists() && seal_path.exists());

                let rep_l2 = store
                    .replay_control_settlement_handoff_report(None)
                    .expect("rep l2");
                assert!(rep_l2.had_io_error && rep_l2.settled_count == 0);
                assert!(
                    primary.exists() && seal_path.exists(),
                    "R44-04: repeated replay with unremovable .seal MUST preserve data file!"
                );

                // Unlock `.seal` -> converges cleanly to applied / applied / write_failed & 0 files!
                drop(guard);
                let rep_ok = store
                    .replay_control_settlement_handoff_report(None)
                    .expect("rep ok");
                assert!(!rep_ok.had_io_error && rep_ok.settled_count == 2);
                assert!(!primary.exists() && !seal_path.exists());
                let failed_cnt = store
                    .fail_pending_shim_control_ops_for_dead_agent(
                        "ag_r44_h",
                        None,
                        &[],
                        "dead shim exit",
                    )
                    .expect("dead fail");
                assert_eq!(failed_cnt, 1);
                assert_eq!(
                    store
                        .get_shim_control_operation_by_op_id("op_h44_1")
                        .expect("o1")[0]
                        .status,
                    "applied"
                );
                assert_eq!(
                    store
                        .get_shim_control_operation_by_op_id("op_h44_2")
                        .expect("o2")[0]
                        .status,
                    "applied"
                );
                assert_eq!(
                    store
                        .get_shim_control_operation_by_op_id("op_h44_3")
                        .expect("o3")[0]
                        .status,
                    "write_failed"
                );
            }
            #[cfg(not(target_os = "macos"))]
            {
                // Healthy forward-append control settles all 3 cleanly!
                write_legacy(&three_h, 2, Some(pfx2_len));
                let rep_ok = store
                    .replay_control_settlement_handoff_report(None)
                    .expect("rep ok");
                assert!(!rep_ok.had_io_error && rep_ok.settled_count == 3);
                assert!(!primary.exists() && !seal_path.exists());
            }
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn unresolved_timeline_gates_tracks_open_and_resolved_requests() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        let ws = WorkspaceSummary {
            workspace_id: "ws_gates".into(),
            title: "Gates".into(),
            cwd: "/tmp".into(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            archived_at: None,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            project_root: Some("/tmp".into()),
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            is_curated: false,
            title_locked: false,
            auto_clustered: false,
            mission_goal: None,
            board_revision: 0,
        };
        store.upsert_workspace(&ws).expect("ws");
        let ag = AgentSummary {
            agent_id: "ag_gates".into(),
            workspace_id: "ws_gates".into(),
            cwd: "/tmp".into(),
            title: "Gate test".into(),
            provider: ProviderKind::Antigravity,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            attention: AttentionState::None,
            latest_seq: 0,
            read_seq: 0,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            parent_agent_id: None,
            parent_host_id: None,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            queued_prompts: Vec::new(),
            handle: Some("gate".into()),
            cluster_suggestion: None,
            task_summary: None,
            is_pinned: false,
            pinned_order: 0,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
        };
        store.upsert_agent(&ag, None).expect("ag");

        store
            .append_timeline_event(
                "ag_gates",
                1,
                None,
                TimelinePayload::PermissionRequest {
                    request_id: "p1".into(),
                    title: "cmd 1".into(),
                    detail: ToolCallDetail::Generic {
                        tool_name: "shell".into(),
                        arguments_json: "{}".into(),
                    },
                    allowed_decisions: vec!["allow".into(), "deny".into()],
                    guardian_assessment: None,
                    plan_approval: None,
                },
            )
            .expect("p1");
        store
            .append_timeline_event(
                "ag_gates",
                1,
                None,
                TimelinePayload::PermissionRequest {
                    request_id: "p2".into(),
                    title: "cmd 2".into(),
                    detail: ToolCallDetail::Generic {
                        tool_name: "shell".into(),
                        arguments_json: "{}".into(),
                    },
                    allowed_decisions: vec!["allow".into(), "deny".into()],
                    guardian_assessment: None,
                    plan_approval: None,
                },
            )
            .expect("p2");
        store
            .append_timeline_event(
                "ag_gates",
                1,
                None,
                TimelinePayload::QuestionRequest {
                    request_id: "q1".into(),
                    questions: vec![],
                },
            )
            .expect("q1");
        store
            .append_timeline_event(
                "ag_gates",
                1,
                None,
                TimelinePayload::PermissionResolved {
                    request_id: "p1".into(),
                    decision: "allow".into(),
                },
            )
            .expect("resolve p1");

        let (open_perms, open_qs) = store
            .list_unresolved_timeline_gates("ag_gates")
            .expect("list unresolved gates");
        assert_eq!(open_perms, vec!["p2".to_string()]);
        assert_eq!(open_qs, vec!["q1".to_string()]);

        store
            .append_timeline_event(
                "ag_gates",
                1,
                None,
                TimelinePayload::PermissionResolved {
                    request_id: "p2".into(),
                    decision: "cancelled".into(),
                },
            )
            .expect("cancel p2");
        store
            .append_timeline_event(
                "ag_gates",
                1,
                None,
                TimelinePayload::QuestionResolved {
                    request_id: "q1".into(),
                    answers: vec![],
                },
            )
            .expect("cancel q1");
        let (open_perms2, open_qs2) = store
            .list_unresolved_timeline_gates("ag_gates")
            .expect("list after settle");
        assert!(open_perms2.is_empty());
        assert!(open_qs2.is_empty());
    }

    #[test]
    fn last_human_prompt_at_is_monotonic_isolated_from_noise_and_backfills_legacy_once() {
        let db_path = std::env::temp_dir().join(format!(
            "orbit_human_prompt_sort_{}.sqlite",
            uuid::Uuid::new_v4().simple()
        ));
        let store = OrbitStore::open(&db_path).expect("open store");
        let t0 = Utc::now() - chrono::Duration::hours(2);
        let t1 = t0 + chrono::Duration::minutes(5);
        let t2 = t0 + chrono::Duration::minutes(10);

        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "Group 1".into(),
                cwd: "/tmp/proj".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: t0,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: Some("/tmp/proj".into()),
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: true,
            })
            .expect("ws1");
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_2".into(),
                title: "Group 2".into(),
                cwd: "/tmp/proj".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: t0,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: Some("/tmp/proj".into()),
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: true,
            })
            .expect("ws2");

        let mk_agent = |id: &str| AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_1".into(),
            cwd: "/tmp/proj".into(),
            title: id.into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: t0,
            updated_at: t0,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(t0),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
        };

        let mut ag_live = mk_agent("ag_live");
        store.upsert_agent(&ag_live, None).expect("upsert live");
        assert_eq!(
            store
                .get_agent("ag_live")
                .expect("get")
                .expect("some")
                .last_human_prompt_at,
            None
        );

        // 1. Monotonic advancement & immunity to older timestamps / upsert_agent(None)
        let eff = store
            .touch_agent_human_prompt_at("ag_live", t2)
            .expect("touch t2");
        assert_eq!(eff, t2);
        let eff_older = store
            .touch_agent_human_prompt_at("ag_live", t1)
            .expect("touch older t1");
        assert_eq!(
            eff_older, t2,
            "older timestamp must never regress last_human_prompt_at"
        );
        ag_live.last_human_prompt_at = Some(t1);
        store
            .upsert_agent(&ag_live, None)
            .expect("upsert with older ts");
        assert_eq!(
            store
                .get_agent("ag_live")
                .expect("get")
                .expect("some")
                .last_human_prompt_at,
            Some(t2),
            "upsert_agent with older timestamp must not regress last_human_prompt_at"
        );
        ag_live.last_human_prompt_at = None;
        store
            .upsert_agent(&ag_live, None)
            .expect("upsert with None");
        assert_eq!(
            store
                .get_agent("ag_live")
                .expect("get")
                .expect("some")
                .last_human_prompt_at,
            Some(t2),
            "upsert_agent with None must not clear last_human_prompt_at"
        );

        // 2. Non-human updates (streaming, status, activity, move workspace, pin, model/mode) do not alter last_human_prompt_at
        store
            .append_timeline_event(
                "ag_live",
                1,
                None,
                TimelinePayload::AssistantMessage {
                    item_id: "m1".into(),
                    text: "reply".into(),
                    streaming: false,
                },
            )
            .expect("assistant msg");
        store
            .update_agent_status(
                "ag_live",
                &AgentStatus::Running {
                    turn_id: "t1".into(),
                },
            )
            .expect("status");
        store
            .touch_agent_activity("ag_live", Utc::now())
            .expect("activity");
        store
            .move_agent_to_workspace("ag_live", "ws_2", true)
            .expect("move ws");
        store
            .set_agent_pinned("ag_live", true, Some(100))
            .expect("pin");
        store
            .update_agent_mode("ag_live", &SessionMode::Auto)
            .expect("mode");
        store
            .update_agent_model("ag_live", Some("claude-sonnet"), None)
            .expect("model");
        let after_noise = store.get_agent("ag_live").expect("get").expect("some");
        assert_eq!(after_noise.last_human_prompt_at, Some(t2));
        assert!(
            after_noise.updated_at > t2,
            "updated_at retains its normal semantics"
        );

        // 3. enqueue_agent_prompt advances last_human_prompt_at on new queue item and is idempotent on retry
        let ag_q = mk_agent("ag_q");
        store.upsert_agent(&ag_q, None).expect("upsert q");
        let q1 = store
            .enqueue_agent_prompt("ag_q", "qid_same", "follow up", "follow up", &[])
            .expect("enqueue 1");
        let ts_after_q1 = store
            .get_agent("ag_q")
            .expect("get q")
            .expect("some")
            .last_human_prompt_at
            .expect("set on enqueue");
        assert_eq!(ts_after_q1, q1.created_at);
        std::thread::sleep(std::time::Duration::from_millis(5));
        let q1_retry = store
            .enqueue_agent_prompt("ag_q", "qid_same", "follow up", "follow up", &[])
            .expect("enqueue retry");
        assert_eq!(q1_retry.created_at, q1.created_at);
        let ts_after_retry = store
            .get_agent("ag_q")
            .expect("get q retry")
            .expect("some")
            .last_human_prompt_at
            .expect("still set");
        assert_eq!(
            ts_after_retry, ts_after_q1,
            "duplicate queue_id retry must not re-advance last_human_prompt_at"
        );

        // 4. Legacy one-time backfill restores max(user_prompt, queued_prompt) and leaves non-human sessions NULL
        let ag_legacy_prompted = mk_agent("ag_legacy_prompted");
        let ag_legacy_empty = mk_agent("ag_legacy_empty");
        store
            .upsert_agent(&ag_legacy_prompted, None)
            .expect("legacy1");
        store.upsert_agent(&ag_legacy_empty, None).expect("legacy2");
        store
            .append_timeline_event(
                "ag_legacy_prompted",
                1,
                None,
                TimelinePayload::UserPrompt {
                    message_id: "u_old".into(),
                    text: "old prompt".into(),
                    badges: vec![],
                },
            )
            .expect("old user prompt");
        store
            .append_timeline_event(
                "ag_legacy_empty",
                1,
                None,
                TimelinePayload::AssistantMessage {
                    item_id: "a_only".into(),
                    text: "system only".into(),
                    streaming: false,
                },
            )
            .expect("assistant only");
        // Simulate pre-upgrade DB by clearing last_human_prompt_at & host_kv backfill marker, then reopen
        {
            let conn = store.conn.lock().expect("lock");
            conn.execute(
                "UPDATE agents SET last_human_prompt_at = NULL WHERE agent_id IN ('ag_legacy_prompted', 'ag_legacy_empty')",
                [],
            )
            .expect("clear col");
            conn.execute(
                "DELETE FROM host_kv WHERE key = ?1",
                params![LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY],
            )
            .expect("clear marker");
        }
        drop(store);

        let reopened = OrbitStore::open(&db_path).expect("reopen for backfill");
        let restored_prompted = reopened
            .get_agent("ag_legacy_prompted")
            .expect("get")
            .expect("some");
        let restored_empty = reopened
            .get_agent("ag_legacy_empty")
            .expect("get")
            .expect("some");
        assert!(
            restored_prompted.last_human_prompt_at.is_some(),
            "legacy session with user_prompt timeline must restore last_human_prompt_at"
        );
        assert_eq!(
            restored_empty.last_human_prompt_at, None,
            "legacy session with zero human prompts must stay None (never copy updated_at)"
        );

        // Verify backfill does NOT re-run on subsequent reopen for post-upgrade NULL sessions
        reopened
            .append_timeline_event(
                "ag_legacy_empty",
                1,
                None,
                TimelinePayload::UserPrompt {
                    message_id: "u_sys_resume".into(),
                    text: "auto resume".into(),
                    badges: vec![],
                },
            )
            .expect("non-human user_prompt event");
        drop(reopened);

        let reopened_again = OrbitStore::open(&db_path).expect("reopen 2");
        assert_eq!(
            reopened_again
                .get_agent("ag_legacy_empty")
                .expect("get")
                .expect("some")
                .last_human_prompt_at,
            None,
            "one-time backfill must not retroactively stamp post-upgrade NULL sessions on restart"
        );
    }

    #[test]
    fn replica_agents_preserve_monotonic_last_human_prompt_at_across_stale_writes_and_reload() {
        let db_path = std::env::temp_dir().join(format!(
            "orbit_replica_hp_{}.sqlite",
            uuid::Uuid::new_v4().simple()
        ));
        let store = OrbitStore::open(&db_path).expect("open");
        let base = Utc::now() - chrono::Duration::hours(2);
        let t1 = base + chrono::Duration::minutes(10);
        let t2 = base + chrono::Duration::minutes(20);
        let t3 = base + chrono::Duration::minutes(30);

        let mut ag = AgentSummary {
            agent_id: "ag_rep".into(),
            workspace_id: "ws_rep".into(),
            cwd: "/tmp/rep".into(),
            title: "Replica".into(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 1,
            timeline_epoch: 0,
            created_at: base,
            updated_at: t2,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(t2),
            last_human_prompt_at: Some(t2),
            queued_prompts: vec![],
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
        };
        store
            .upsert_replica_agents("host_a", std::slice::from_ref(&ag))
            .expect("initial batch");

        // Stale single update with older timestamp must not regress persisted value
        let mut stale_older = ag.clone();
        stale_older.last_human_prompt_at = Some(t1);
        store
            .upsert_single_replica_agent("host_a", &stale_older)
            .expect("stale single older");
        assert_eq!(
            store.list_replica_agents("host_a").expect("list")[0].last_human_prompt_at,
            Some(t2)
        );

        // Stale batch snapshot from older daemon (None) must not erase persisted value
        let mut stale_none = ag.clone();
        stale_none.last_human_prompt_at = None;
        store
            .upsert_replica_agents("host_a", std::slice::from_ref(&stale_none))
            .expect("stale batch none");
        assert_eq!(
            store.list_replica_agents("host_a").expect("list")[0].last_human_prompt_at,
            Some(t2)
        );

        // Newer single update advances persisted value and survives DB reopen
        ag.last_human_prompt_at = Some(t3);
        store
            .upsert_single_replica_agent("host_a", &ag)
            .expect("newer single");
        drop(store);

        let reopened = OrbitStore::open(&db_path).expect("reopen");
        assert_eq!(
            reopened.list_replica_agents("host_a").expect("list")[0].last_human_prompt_at,
            Some(t3),
            "monotonic replica last_human_prompt_at must survive client restart"
        );
        let _ = std::fs::remove_file(&db_path);
    }

    #[test]
    fn enqueue_agent_prompt_dedups_already_persisted_user_prompt_message_id() {
        let store = OrbitStore::open_in_memory().expect("mem");
        let base = Utc::now() - chrono::Duration::hours(1);
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "WS".into(),
                cwd: "/tmp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: base,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        let ag = AgentSummary {
            agent_id: "ag_dedup".into(),
            workspace_id: "ws_1".into(),
            cwd: "/tmp".into(),
            title: "Dedup".into(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: base,
            updated_at: base,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(base),
            last_human_prompt_at: Some(base),
            queued_prompts: vec![],
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
        };
        store.upsert_agent(&ag, None).expect("upsert");
        let ev = store
            .append_timeline_event(
                "ag_dedup",
                1,
                None,
                TimelinePayload::UserPrompt {
                    message_id: "qid_consumed".into(),
                    text: "already delivered".into(),
                    badges: vec![],
                },
            )
            .expect("append user prompt");
        let t_recorded = store
            .touch_agent_human_prompt_at("ag_dedup", ev.timestamp)
            .expect("touch");

        std::thread::sleep(std::time::Duration::from_millis(10));
        let retry = store
            .enqueue_agent_prompt(
                "ag_dedup",
                "qid_consumed",
                "already delivered",
                "already delivered",
                &[],
            )
            .expect("retry after consume");
        assert_eq!(retry.queue_id, "qid_consumed");
        let ag_after = store.get_agent("ag_dedup").expect("get").expect("some");
        assert!(
            ag_after.queued_prompts.is_empty(),
            "late retry of already-consumed queue_id must not re-insert into queue"
        );
        assert_eq!(
            ag_after.last_human_prompt_at,
            Some(t_recorded),
            "late retry of already-consumed queue_id must not re-advance last_human_prompt_at"
        );
    }

    #[test]
    fn legacy_human_prompt_backfill_excludes_synthetic_resume_plan_and_subagent_initial_prompts() {
        let db_path = std::env::temp_dir().join(format!(
            "orbit_backfill_synth_{}.sqlite",
            uuid::Uuid::new_v4().simple()
        ));
        let store = OrbitStore::open(&db_path).expect("open");
        let base = Utc::now() - chrono::Duration::hours(2);
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "WS".into(),
                cwd: "/tmp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: base,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        let mk = |id: &str, parent: Option<&str>, bg: bool| AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_1".into(),
            cwd: "/tmp".into(),
            title: id.into(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: parent.map(ToOwned::to_owned),
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: base,
            updated_at: base,
            archived_at: None,
            background: bg,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(base),
            last_human_prompt_at: None,
            queued_prompts: vec![],
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
        };

        store
            .upsert_agent(&mk("ag_resume_only", None, false), None)
            .expect("1");
        store
            .upsert_agent(&mk("ag_human_then_synth", None, false), None)
            .expect("2");
        store
            .upsert_agent(&mk("ag_sub_only_init", Some("ag_parent"), false), None)
            .expect("3");

        // 1. Only startup auto-resume -> must remain None
        store
            .append_timeline_event(
                "ag_resume_only",
                1,
                None,
                TimelinePayload::UserPrompt {
                    message_id: "u_res".into(),
                    text: "Resume working.".into(),
                    badges: vec![],
                },
            )
            .expect("resume only");

        // 2. Real human prompt followed by auto-resume and plan-approval follow-up -> restores real human prompt
        let real_ev = store
            .append_timeline_event(
                "ag_human_then_synth",
                1,
                None,
                TimelinePayload::UserPrompt {
                    message_id: "u_real".into(),
                    text: "Please fix the sorting bug".into(),
                    badges: vec![],
                },
            )
            .expect("real prompt");
        std::thread::sleep(std::time::Duration::from_millis(10));
        store
            .append_timeline_event(
                "ag_human_then_synth",
                1,
                None,
                TimelinePayload::UserPrompt {
                    message_id: "u_res2".into(),
                    text: "Resume working.".into(),
                    badges: vec![],
                },
            )
            .expect("later resume");
        store
            .append_timeline_event(
                "ag_human_then_synth",
                1,
                None,
                TimelinePayload::UserPrompt {
                    message_id: "u_plan".into(),
                    text: "Approved plan and started build.".into(),
                    badges: vec![],
                },
            )
            .expect("later plan followup");

        // 3. Subagent with only seq == 1 initial prompt -> must remain None
        store
            .append_timeline_event(
                "ag_sub_only_init",
                1,
                None,
                TimelinePayload::UserPrompt {
                    message_id: "u_sub_init".into(),
                    text: "Analyze files and report back".into(),
                    badges: vec![],
                },
            )
            .expect("sub init");

        // Clear backfill marker and column to trigger one-time migration on reopen
        {
            let conn = store.conn.lock().expect("lock");
            conn.execute("UPDATE agents SET last_human_prompt_at = NULL", [])
                .expect("clear");
            conn.execute(
                "DELETE FROM host_kv WHERE key = ?1",
                params![LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY],
            )
            .expect("clear marker");
        }
        drop(store);

        let reopened = OrbitStore::open(&db_path).expect("reopen");
        assert_eq!(
            reopened
                .get_agent("ag_resume_only")
                .expect("get")
                .expect("some")
                .last_human_prompt_at,
            None,
            "session with only synthetic Resume working. must stay None"
        );
        assert_eq!(
            reopened
                .get_agent("ag_human_then_synth")
                .expect("get")
                .expect("some")
                .last_human_prompt_at,
            Some(real_ev.timestamp),
            "backfill must restore real human prompt timestamp, ignoring later synthetic prompts"
        );
        assert_eq!(
            reopened
                .get_agent("ag_sub_only_init")
                .expect("get")
                .expect("some")
                .last_human_prompt_at,
            None,
            "legacy subagent with only seq=1 initial prompt must stay None"
        );
        let _ = std::fs::remove_file(&db_path);
    }

    #[test]
    fn rewind_agent_timeline_clamps_read_seq_and_resets_attention_at_zero() {
        let store = OrbitStore::open_in_memory().expect("in-memory store");
        let now = Utc::now();
        let aid = "ag_rewind_read_seq";
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_rewind".into(),
                title: "Rewind WS".into(),
                cwd: "/tmp/rewind".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert workspace");
        let summary = AgentSummary {
            agent_id: aid.into(),
            workspace_id: "ws_rewind".into(),
            cwd: "/tmp/rewind".into(),
            title: "Rewind Test".into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::Finished,
            last_activity_at: None,
            last_human_prompt_at: None,
            queued_prompts: vec![],
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
        };
        store.upsert_agent(&summary, None).expect("upsert agent");

        let ev1 = store
            .append_timeline_event(
                aid,
                1,
                Some("t1"),
                TimelinePayload::UserPrompt {
                    message_id: "u1".into(),
                    text: "first".into(),
                    badges: vec![],
                },
            )
            .expect("ev1");
        let ev2 = store
            .append_timeline_event(
                aid,
                1,
                Some("t2"),
                TimelinePayload::UserPrompt {
                    message_id: "u2".into(),
                    text: "second".into(),
                    badges: vec![],
                },
            )
            .expect("ev2");
        store
            .mark_agent_read_seq(aid, Some(500))
            .expect("mark read 500");

        // Partial rewind before ev2: latest_seq drops to ev1.seq, read_seq clamps to ev1.seq.
        let partial = store
            .rewind_agent_timeline(aid, ev2.seq)
            .expect("partial rewind")
            .expect("agent exists");
        assert_eq!(partial.agent.latest_seq, ev1.seq);
        assert_eq!(partial.agent.read_seq, ev1.seq);

        // Full rewind before ev1: latest_seq -> 0, read_seq -> 0, attention -> None.
        let full = store
            .rewind_agent_timeline(aid, ev1.seq)
            .expect("full rewind")
            .expect("agent exists");
        assert_eq!(full.agent.latest_seq, 0);
        assert_eq!(full.agent.read_seq, 0);
        assert_eq!(full.agent.attention, AttentionState::None);
    }

    #[test]
    fn upgrade_from_v0_11_16_legacy_schema_preserves_data_and_creates_partial_index() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_store_v0_11_16_upgrade_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("create temp dir");
        let db_path = dir.join("desktop-client.sqlite");

        // Construct a real-world pre-v0.11.17 (v0.11.16) database on disk where
        // `timeline_events` has 8 columns (NO `source_shim_seq`, `source_shim_gen`, or
        // `first_source_shim_seq`) and `PRAGMA user_version = 6`.
        {
            let conn = Connection::open(&db_path).expect("open raw legacy db");
            conn.execute_batch(
                "
                CREATE TABLE workspaces (
                    workspace_id TEXT PRIMARY KEY,
                    title        TEXT NOT NULL,
                    cwd          TEXT NOT NULL,
                    git_branch   TEXT,
                    is_worktree  INTEGER NOT NULL DEFAULT 0,
                    updated_at   TEXT NOT NULL
                );
                CREATE TABLE agents (
                    agent_id        TEXT PRIMARY KEY,
                    workspace_id    TEXT NOT NULL REFERENCES workspaces(workspace_id) ON DELETE CASCADE,
                    cwd             TEXT NOT NULL,
                    title           TEXT NOT NULL,
                    provider_json   TEXT NOT NULL,
                    model           TEXT,
                    effort_json     TEXT,
                    mode_json       TEXT NOT NULL,
                    status_json     TEXT NOT NULL,
                    parent_agent_id TEXT,
                    persistence_ref TEXT,
                    latest_seq      INTEGER NOT NULL DEFAULT 0,
                    timeline_epoch  INTEGER NOT NULL DEFAULT 0,
                    created_at      TEXT NOT NULL,
                    updated_at      TEXT NOT NULL
                );
                CREATE TABLE timeline_events (
                    seq          INTEGER PRIMARY KEY AUTOINCREMENT,
                    epoch        INTEGER NOT NULL,
                    agent_id     TEXT NOT NULL REFERENCES agents(agent_id) ON DELETE CASCADE,
                    turn_id      TEXT,
                    timestamp    TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    event_type   TEXT,
                    coalesce_key TEXT
                );
                CREATE TABLE client_hosts (
                    host_id               TEXT PRIMARY KEY,
                    display_name          TEXT NOT NULL,
                    daemon_pubkey_b64     TEXT NOT NULL,
                    direct_endpoints_json TEXT NOT NULL,
                    relay_url             TEXT,
                    pairing_secret        TEXT NOT NULL DEFAULT '',
                    mesh_participate      INTEGER NOT NULL DEFAULT 1,
                    meta_json             TEXT,
                    updated_at            TEXT NOT NULL
                );
                CREATE TABLE client_projects (
                    project_id       TEXT PRIMARY KEY,
                    host_id          TEXT NOT NULL,
                    name             TEXT NOT NULL,
                    directories_json TEXT NOT NULL,
                    updated_at_ms    INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE client_replica_workspaces (
                    host_id      TEXT NOT NULL,
                    workspace_id TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    PRIMARY KEY (host_id, workspace_id)
                );
                CREATE TABLE client_replica_agents (
                    host_id      TEXT NOT NULL,
                    agent_id     TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    PRIMARY KEY (host_id, agent_id)
                );
                CREATE TABLE client_replica_events (
                    agent_id     TEXT NOT NULL,
                    seq          INTEGER NOT NULL,
                    epoch        INTEGER NOT NULL,
                    turn_id      TEXT,
                    timestamp    TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    event_type   TEXT,
                    coalesce_key TEXT,
                    PRIMARY KEY (agent_id, seq)
                );
                CREATE TABLE client_replica_cursors (
                    agent_id       TEXT PRIMARY KEY,
                    contiguous_seq INTEGER NOT NULL DEFAULT 0,
                    has_older      INTEGER NOT NULL DEFAULT 0
                );
                PRAGMA user_version = 6;
                ",
            )
            .expect("seed v0.11.16 schema");

            let open_assistant_payload =
                serde_json::to_string(&TimelinePayload::AssistantMessage {
                    item_id: "legacy_open_item".into(),
                    text: "partial answer".into(),
                    streaming: true,
                })
                .expect("serialize open assistant payload");

            conn.execute(
                "INSERT INTO workspaces (workspace_id, title, cwd, is_worktree, updated_at)
                 VALUES ('ws_legacy', 'Legacy WS', '/tmp/legacy', 0, '2026-12-01T12:00:00Z')",
                [],
            )
            .expect("insert workspace");
            conn.execute(
                "INSERT INTO agents (
                    agent_id, workspace_id, cwd, title, provider_json, mode_json, status_json,
                    latest_seq, timeline_epoch, created_at, updated_at
                 ) VALUES (
                    'ag_legacy', 'ws_legacy', '/tmp/legacy', 'Legacy Agent',
                    '\"claude_code\"', '\"default\"', '\"idle\"',
                    1, 1, '2026-12-01T12:00:00Z', '2026-12-01T12:00:00Z'
                 )",
                [],
            )
            .expect("insert agent");
            conn.execute(
                "INSERT INTO timeline_events (
                    seq, epoch, agent_id, turn_id, timestamp, payload_json, event_type, coalesce_key
                 ) VALUES (
                    1, 1, 'ag_legacy', 't_legacy', '2026-12-01T12:00:01Z', ?1,
                    'assistant_message', 'item_id:legacy_open_item'
                 )",
                params![open_assistant_payload],
            )
            .expect("insert legacy timeline event");
            conn.execute(
                "INSERT INTO client_hosts (
                    host_id, display_name, daemon_pubkey_b64, direct_endpoints_json,
                    pairing_secret, mesh_participate, updated_at
                 ) VALUES (
                    'host_legacy_1', 'MacBook Pro', 'pk_b64', '[\"ws://127.0.0.1:6868/ws\"]',
                    'secret_legacy', 1, '2026-12-01T12:00:00Z'
                 )",
                [],
            )
            .expect("insert client_host");
            conn.execute(
                "INSERT INTO client_projects (project_id, host_id, name, directories_json, updated_at_ms)
                 VALUES ('proj_legacy_1', 'host_legacy_1', 'orbit', '[\"/tmp/legacy\"]', 1796139268000)",
                [],
            )
            .expect("insert client_project");
        }

        // Opening the legacy DB must migrate cleanly without failing on missing `source_shim_seq`.
        let store = OrbitStore::open(&db_path).expect("upgrade v0.11.16 store");

        let hosts = store.list_client_hosts().expect("list_client_hosts");
        assert_eq!(hosts.len(), 1);
        assert_eq!(hosts[0].host_id, "host_legacy_1");
        assert_eq!(hosts[0].display_name, "MacBook Pro");

        let projects = store.list_client_projects().expect("list_client_projects");
        assert_eq!(projects.len(), 1);
        assert_eq!(projects[0].project_id, "proj_legacy_1");

        let workspaces = store.list_workspaces().expect("list_workspaces");
        assert_eq!(workspaces.len(), 1);
        assert_eq!(workspaces[0].workspace_id, "ws_legacy");

        let agents = store.list_agents(None).expect("list_agents");
        assert_eq!(agents.len(), 1);
        assert_eq!(agents[0].agent_id, "ag_legacy");

        let open_segments =
            store.list_open_streaming_assistant_segments_with_source("ag_legacy", Some("t_legacy"));
        assert_eq!(open_segments.len(), 1);
        assert_eq!(open_segments[0].item_id, "legacy_open_item");
        assert_eq!(open_segments[0].source_shim_seq, 0);

        {
            let conn = store.conn.lock().expect("lock");
            for col in [
                "source_shim_seq",
                "source_shim_gen",
                "first_source_shim_seq",
            ] {
                assert!(
                    table_has_column(&conn, "timeline_events", col).expect("table_has_column"),
                    "timeline_events must contain migrated column {col}"
                );
            }
            let user_ver: i64 = conn
                .query_row("PRAGMA user_version", [], |r| r.get(0))
                .expect("user_version");
            assert_eq!(user_ver, 6);

            let mut stmt = conn
                .prepare(
                    "EXPLAIN QUERY PLAN
                     SELECT seq, payload_json
                     FROM timeline_events
                     WHERE agent_id = 'ag_legacy'
                       AND event_type = 'assistant_message'
                       AND source_shim_seq = 0
                       AND json_extract(payload_json, '$.streaming') = 1",
                )
                .expect("explain");
            let details: Vec<String> = stmt
                .query_map([], |r| r.get::<_, String>(3))
                .expect("query plan")
                .flatten()
                .collect();
            assert!(
                details
                    .iter()
                    .any(|d| d.contains("idx_timeline_events_unseq_open_assistant")),
                "upgraded DB must build and use partial index, plan={details:?}"
            );
        }

        drop(store);
        // Second open must remain idempotent.
        let reopened = OrbitStore::open(&db_path).expect("reopen upgraded store");
        assert_eq!(
            reopened.list_client_hosts().expect("hosts on reopen").len(),
            1
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn upgrade_from_ancient_schema_without_event_type_or_fast_mode_with_legacy_op_seq() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_store_ancient_upgrade_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("create temp dir");
        let db_path = dir.join("orbit.db");

        // Simulate a database missing both `timeline_events.event_type` / `source_shim_seq`
        // AND `agents.effort_json` / `agents.fast_mode`, while also containing a legacy
        // `shim_control_operations` row (`op_seq = 0`) that triggers `has_legacy_zero_op_seq`
        // provenance verification (`agent_current_field_matches_target_tx`).
        {
            let conn = Connection::open(&db_path).expect("open raw ancient db");
            conn.execute_batch(
                "
                CREATE TABLE workspaces (
                    workspace_id TEXT PRIMARY KEY,
                    title        TEXT NOT NULL,
                    cwd          TEXT NOT NULL,
                    git_branch   TEXT,
                    is_worktree  INTEGER NOT NULL DEFAULT 0,
                    updated_at   TEXT NOT NULL
                );
                CREATE TABLE agents (
                    agent_id        TEXT PRIMARY KEY,
                    workspace_id    TEXT NOT NULL REFERENCES workspaces(workspace_id) ON DELETE CASCADE,
                    cwd             TEXT NOT NULL,
                    title           TEXT NOT NULL,
                    provider_json   TEXT NOT NULL,
                    model           TEXT,
                    mode_json       TEXT NOT NULL,
                    status_json     TEXT NOT NULL,
                    parent_agent_id TEXT,
                    persistence_ref TEXT,
                    latest_seq      INTEGER NOT NULL DEFAULT 0,
                    created_at      TEXT NOT NULL,
                    updated_at      TEXT NOT NULL
                );
                CREATE TABLE timeline_events (
                    seq          INTEGER PRIMARY KEY AUTOINCREMENT,
                    epoch        INTEGER NOT NULL,
                    agent_id     TEXT NOT NULL REFERENCES agents(agent_id) ON DELETE CASCADE,
                    turn_id      TEXT,
                    timestamp    TEXT NOT NULL,
                    payload_json TEXT NOT NULL
                );
                CREATE TABLE shim_control_operations (
                    op_id                TEXT NOT NULL,
                    sub_index            INTEGER NOT NULL DEFAULT 0,
                    agent_id             TEXT NOT NULL,
                    shim_generation_id   TEXT NOT NULL,
                    shim_instance_id     TEXT NOT NULL DEFAULT '',
                    rpc_key              TEXT NOT NULL,
                    rpc_id_num           INTEGER NOT NULL DEFAULT 0,
                    method               TEXT NOT NULL DEFAULT '',
                    target_field         TEXT NOT NULL DEFAULT '',
                    target_value         TEXT NOT NULL DEFAULT '',
                    status               TEXT NOT NULL DEFAULT 'reserved',
                    error_message        TEXT NOT NULL DEFAULT '',
                    resolved_at_shim_seq INTEGER NOT NULL DEFAULT 0,
                    created_at           TEXT NOT NULL,
                    updated_at           TEXT NOT NULL,
                    PRIMARY KEY (op_id, sub_index)
                );
                CREATE TABLE agent_field_versions (
                    agent_id   TEXT NOT NULL,
                    field      TEXT NOT NULL,
                    version    INTEGER NOT NULL DEFAULT 0,
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY (agent_id, field)
                );
                ",
            )
            .expect("seed ancient schema");

            conn.execute(
                "INSERT INTO workspaces (workspace_id, title, cwd, is_worktree, updated_at)
                 VALUES ('ws_old', 'Old WS', '/tmp/old', 0, '2026-12-01T10:00:00Z')",
                [],
            )
            .expect("insert ws");
            conn.execute(
                "INSERT INTO agents (
                    agent_id, workspace_id, cwd, title, provider_json, mode_json, status_json,
                    latest_seq, created_at, updated_at
                 ) VALUES (
                    'ag_old', 'ws_old', '/tmp/old', 'Old Agent',
                    '\"claude_code\"', '\"default\"', '\"idle\"',
                    0, '2026-12-01T10:00:00Z', '2026-12-01T10:00:00Z'
                 )",
                [],
            )
            .expect("insert ag");
            conn.execute(
                "INSERT INTO shim_control_operations (
                    op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                    rpc_key, rpc_id_num, method, target_field, target_value,
                    status, error_message, resolved_at_shim_seq, created_at, updated_at
                 ) VALUES (
                    'op_legacy_fast', 0, 'ag_old', 'gen_1', 'inst_1',
                    'n:1', 1, 'set_fast_mode', 'fast_mode', 'false',
                    'applied', '', 10, '2026-12-01T10:00:01Z', '2026-12-01T10:00:01Z'
                 )",
                [],
            )
            .expect("insert legacy op");
            conn.execute(
                "INSERT INTO agent_field_versions (agent_id, field, version, updated_at)
                 VALUES ('ag_old', 'fast_mode', 1, '2026-12-01T10:00:01Z')",
                [],
            )
            .expect("insert legacy field version");
        }

        let store = OrbitStore::open(&db_path).expect("upgrade ancient store");
        let (op_seq, ver, source_op_id): (i64, i64, String) = {
            let conn = store.conn.lock().expect("lock");
            let op_seq: i64 = conn
                .query_row(
                    "SELECT op_seq FROM shim_control_operations WHERE op_id = 'op_legacy_fast'",
                    [],
                    |r| r.get(0),
                )
                .expect("op_seq");
            let (ver, src): (i64, String) = conn
                .query_row(
                    "SELECT version, source_op_id FROM agent_field_versions WHERE agent_id = 'ag_old' AND field = 'fast_mode'",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .expect("field version");
            (op_seq, ver, src)
        };
        assert_eq!(op_seq, 1);
        assert_eq!(ver, 1);
        assert_eq!(source_op_id, "op_legacy_fast");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn remove_queued_prompt_and_cancel_unverified_dispatch_deletes_unsent_and_protects_delivered() {
        let store = OrbitStore::open_in_memory().expect("mem");
        let base = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_qdel".into(),
                title: "WS".into(),
                cwd: "/tmp".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: base,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_qdel".into(),
                    workspace_id: "ws_qdel".into(),
                    cwd: "/tmp".into(),
                    title: "QDel".into(),
                    provider: ProviderKind::Codex,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Running {
                        turn_id: "t_cur".into(),
                    },
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: base,
                    updated_at: base,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(base),
                    last_human_prompt_at: Some(base),
                    queued_prompts: vec![],
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                },
                None,
            )
            .expect("agent");

        // 1. Plain unsent queued item (no pending_prompt_dispatches row): must delete cleanly.
        store
            .enqueue_agent_prompt("ag_qdel", "q_plain", "hello", "hello", &[])
            .expect("enqueue plain");
        let removed_plain = store
            .remove_queued_prompt_and_cancel_unverified_dispatch(
                "ag_qdel",
                "q_plain",
                "u_q_q_plain",
            )
            .expect("remove plain");
        assert!(removed_plain);
        assert!(
            store
                .peek_queued_prompt("ag_qdel", "q_plain")
                .expect("peek plain")
                .is_none()
        );

        // 2. Queued item with unverified `'prepared'` dispatch row: must delete both queue & pending row.
        store
            .enqueue_agent_prompt("ag_qdel", "q_prep", "prepared", "prepared", &[])
            .expect("enqueue prep");
        let prep_req = ProtectiveQueueCommitRequest {
            agent_id: "ag_qdel",
            queue_id: "q_prep",
            message_id: "u_q_q_prep",
            turn_id: "t_prep",
            visible_text: "prepared",
            badges: Vec::new(),
            tree_oid: None,
        };
        store
            .record_pending_prompt_dispatch(&prep_req, Some("q_prep"))
            .expect("record prepared");
        let removed_prep = store
            .remove_queued_prompt_and_cancel_unverified_dispatch("ag_qdel", "q_prep", "u_q_q_prep")
            .expect("remove prep");
        assert!(removed_prep);
        assert!(
            store
                .peek_queued_prompt("ag_qdel", "q_prep")
                .expect("peek prep")
                .is_none()
        );
        assert!(
            store
                .get_pending_prompt_dispatch("ag_qdel", "u_q_q_prep")
                .expect("pending prep")
                .is_none()
        );

        // 3. Queued item with confirmed `'delivered'` dispatch row: must refuse deletion and keep both.
        store
            .enqueue_agent_prompt("ag_qdel", "q_deliv", "delivered", "delivered", &[])
            .expect("enqueue deliv");
        let deliv_req = ProtectiveQueueCommitRequest {
            agent_id: "ag_qdel",
            queue_id: "q_deliv",
            message_id: "u_q_q_deliv",
            turn_id: "t_deliv",
            visible_text: "delivered",
            badges: Vec::new(),
            tree_oid: None,
        };
        store
            .record_pending_prompt_dispatch(&deliv_req, Some("q_deliv"))
            .expect("record deliv");
        store
            .mark_pending_prompt_dispatch_delivered("ag_qdel", "u_q_q_deliv")
            .expect("mark delivered");
        let removed_deliv = store
            .remove_queued_prompt_and_cancel_unverified_dispatch(
                "ag_qdel",
                "q_deliv",
                "u_q_q_deliv",
            )
            .expect("refuse deliv");
        assert!(!removed_deliv);
        assert!(
            store
                .peek_queued_prompt("ag_qdel", "q_deliv")
                .expect("peek deliv")
                .is_some()
        );
    }
}
