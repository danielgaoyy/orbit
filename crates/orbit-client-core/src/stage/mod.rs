//! Semantic conversation turn coalescing, tool step descriptors, thinking headline extraction,
//! session insights derivation, and work-summary bucketing shared across Desktop, iOS (SwiftUI),
//! Android (Compose), and HarmonyOS (ArkUI V2).

use std::collections::{HashMap, HashSet};

use orbit_protocol::{TimelineOutlinePrompt, ToolCallStatus};
use serde::{Deserialize, Serialize};

use self::insights::{
    contains_ascii_case_insensitive, is_generic_subagent_role, resolve_subagent_display_role,
};
use crate::render::{DiffFileView, RichBlockView};
pub use crate::subagents::{
    FleetAgentNodeRef, MAX_SUBAGENT_LINEAGE_DEPTH, SubagentLineageStepView,
    collect_ancestor_lineage, collect_descendant_subagents,
};
use crate::viewmodel::{AgentCardView, TimelineItemView};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnFileDiffSummaryView {
    pub path: String,
    pub additions: u32,
    pub deletions: u32,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnWorkCountsView {
    pub edited_file_count: u32,
    pub created_file_count: u32,
    pub command_count: u32,
    pub read_file_count: u32,
    pub search_count: u32,
    pub subagent_count: u32,
    pub mcp_server_count: u32,
    pub other_tool_count: u32,
    pub thought_count: u32,
    pub narration_count: u32,
    pub action_steps: u32,
    pub total_steps: u32,
    pub failed_count: u32,
    pub denied_count: u32,
    pub unrecovered_failure_count: u32,
    pub additions: u32,
    pub deletions: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkSummaryClauseKind {
    EditedFiles,
    CreatedFiles,
    ReadFiles,
    SearchedFiles,
    LookedForFiles,
    SearchedWeb,
    RanCommands,
    RanAgents,
    UsedIntegration,
    UsedTools,
    UpdatedPlan,
    Thought,
    AskedQuestion,
    CheckedPermissions,
    Notes,
    Declined,
    CompletedSteps,
}

/// Structured work summary clause enabling native client localization without regex-parsing English labels.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkSummaryClauseView {
    pub kind: WorkSummaryClauseKind,
    #[serde(default)]
    pub count: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub failed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkSummaryResultView {
    pub counts: TurnWorkCountsView,
    /// Structured summary clauses for lossless non-English localization.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub clauses: Vec<WorkSummaryClauseView>,
    /// Settled collapsed summary label (e.g. `Edited 2 files, ran a command`, `Read omni-composer.tsx`, `Thought for 6s`).
    pub label: String,
    /// Active streaming summary label while steps are still in flight (e.g. `Reading omni-composer.tsx…`, `Thinking`).
    pub live_label: String,
    /// Optional muted secondary context for live status (e.g. active thinking headline).
    #[serde(default)]
    pub live_detail: Option<String>,
    /// Whether the primary `label` already embeds failure wording (e.g. `Command failed`).
    pub label_includes_failure: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnCompactionItemView {
    pub seq: u64,
    pub label: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolStepKind {
    FileRead,
    FileCreate,
    FileEdit,
    Search,
    Shell,
    Subagent,
    Generic,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolIconKind {
    Shell,
    FileRead,
    FileCreate,
    FileEdit,
    SearchText,
    SearchFiles,
    Web,
    Subagent,
    Timer,
    Message,
    Plan,
    Mcp,
    #[default]
    Generic,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolStepDescriptorView {
    pub kind: ToolStepKind,
    #[serde(default)]
    pub icon_kind: ToolIconKind,
    /// Canonical snake_case verb/action key for native i18n (`file_read`, `file_edit`, `shell`, etc.).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub verb_key: String,
    pub verb: String,
    pub target: String,
    pub secondary_meta: Option<String>,
    pub open_path: Option<String>,
    pub additions: u32,
    pub deletions: u32,
    pub exit_code: Option<i32>,
    pub is_running: bool,
    pub is_failed: bool,
    pub is_denied: bool,
    pub has_expandable_detail: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum TurnLiveSegmentView {
    StepGroup {
        key: String,
        first_seq: u64,
        items: Vec<TimelineItemView>,
        summary: WorkSummaryResultView,
        #[serde(default)]
        thought_duration_ms: Option<i64>,
        #[serde(default)]
        work_duration_ms: Option<i64>,
        #[serde(default)]
        started_at_ms: Option<i64>,
        #[serde(default)]
        latest_activity_ms: Option<i64>,
        /// True when subsequent prose or another segment has already started after this step batch.
        has_following_content: bool,
        /// True if any tool call inside this group is currently `running`.
        has_running_step: bool,
        /// Zero-based ordinal of this step group within the turn's displayed segments.
        #[serde(default)]
        work_ordinal: u32,
        /// Per-group deterministic folding and trailing-failure hint.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        fold_hint: Option<TurnFoldHintView>,
    },
    AssistantMessage {
        key: String,
        item: TimelineItemView,
    },
    AgentMessage {
        key: String,
        item: TimelineItemView,
    },
    Notice {
        key: String,
        item: TimelineItemView,
    },
    Compaction {
        key: String,
        label: String,
    },
    Wakeup {
        key: String,
        label: String,
    },
}

pub const LONG_STEP_LIST_THRESHOLD: u32 = 12;
pub const RECENT_VISIBLE_STEP_COUNT: u32 = 8;

/// Canonical stage stall & streaming tail silence thresholds shared across Desktop, iOS, Android, and HarmonyOS.
pub const STAGE_STALL_SOFT_MS: i64 = 30_000;
pub const STAGE_STALL_HARD_MS: i64 = 90_000;
pub const STAGE_STREAMING_TAIL_SILENCE_MS: i64 = 10_000;

/// Coarse stall classification for an active stage turn.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StageStallLevel {
    #[default]
    None,
    /// Pending / queued without visible progress beyond `STAGE_STALL_SOFT_MS` (30s).
    Soft,
    /// Silent or non-progressing active turn beyond `STAGE_STALL_HARD_MS` (90s).
    Hard,
}

/// Evaluates whether an active turn has stalled using unified `30s` / `90s` thresholds.
pub fn compute_stage_stall_level(
    has_active_item: bool,
    is_network_offline: bool,
    latest_activity_ms: Option<i64>,
    latest_visible_progress_ms: Option<i64>,
    now_ms: i64,
) -> StageStallLevel {
    if !has_active_item || is_network_offline {
        return StageStallLevel::None;
    }
    let silent_ms = latest_activity_ms
        .filter(|&ts| ts > 0)
        .map(|ts| now_ms.saturating_sub(ts).max(0));
    let no_progress_ms = latest_visible_progress_ms
        .filter(|&ts| ts > 0)
        .map(|ts| now_ms.saturating_sub(ts).max(0));
    let activity_gap_ms = match (latest_activity_ms, latest_visible_progress_ms) {
        (Some(act), Some(prog)) if act > 0 && prog > 0 => Some(act.saturating_sub(prog).max(0)),
        _ => None,
    };
    if silent_ms.is_some_and(|ms| ms >= STAGE_STALL_HARD_MS)
        || no_progress_ms.is_some_and(|ms| ms >= STAGE_STALL_HARD_MS)
        || activity_gap_ms.is_some_and(|ms| ms >= STAGE_STALL_HARD_MS)
    {
        return StageStallLevel::Hard;
    }
    if silent_ms.is_some_and(|ms| ms >= STAGE_STALL_SOFT_MS)
        || no_progress_ms.is_some_and(|ms| ms >= STAGE_STALL_SOFT_MS)
    {
        return StageStallLevel::Soft;
    }
    StageStallLevel::None
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum AgentMessageVisibility {
    Hidden,
    DirectPromptBubble,
    #[default]
    InlineCard,
}

fn default_fold_threshold() -> u32 {
    LONG_STEP_LIST_THRESHOLD
}

fn default_fold_recent_visible() -> u32 {
    RECENT_VISIBLE_STEP_COUNT
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnFoldHintView {
    #[serde(default = "default_fold_threshold")]
    pub threshold: u32,
    #[serde(default = "default_fold_recent_visible")]
    pub recent_visible: u32,
    #[serde(default)]
    pub hidden_count: u32,
    #[serde(default)]
    pub is_worked_only_foldable: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trailing_failure_start: Option<u32>,
}

fn is_zero_u64(v: &u64) -> bool {
    *v == 0
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StageTurnView {
    pub key: String,
    pub turn_index: u32,
    pub anchor_seq: u64,
    pub user_prompt: Option<TimelineItemView>,
    #[serde(default)]
    pub agent_message: Option<TimelineItemView>,
    pub is_compaction_command: bool,
    /// Intermediate steps prior to `terminal_reply` (eligible for pre-reply auto-fold).
    pub folded_steps: Vec<TimelineItemView>,
    /// Aggregated counts of work performed inside `folded_steps`.
    pub work_counts: TurnWorkCountsView,
    /// Structured summary clauses matching `work_summary_label` for native i18n rendering.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub work_summary_clauses: Vec<WorkSummaryClauseView>,
    /// Settled summary sentence for `folded_steps` (`Edited 2 files, ran a command`).
    pub work_summary_label: String,
    /// Streaming summary label while steps in `folded_steps` are in flight.
    pub work_summary_live_label: String,
    /// Optional muted secondary detail for live status (e.g. active thinking headline).
    #[serde(default)]
    pub work_summary_live_detail: Option<String>,
    /// Whether `work_summary_label` already states failure (`Command failed`).
    pub work_summary_includes_failure: bool,
    /// Duration of thinking blocks in milliseconds when >= 1000ms.
    pub thought_duration_ms: Option<i64>,
    /// Computed work duration in ms across `folded_steps` up to `terminal_reply` when >= 1000ms.
    #[serde(default)]
    pub work_duration_ms: Option<i64>,
    /// End-to-end turn duration in milliseconds when timestamps are available.
    pub turn_duration_ms: Option<i64>,
    /// Final synthesis reply of the turn, kept visible when pre-reply work folds.
    pub terminal_reply: Option<TimelineItemView>,
    /// Most recent non-empty assistant message anywhere in the turn (used for Copy action).
    #[serde(default)]
    pub last_assistant_reply: Option<TimelineItemView>,
    /// Notices (warnings/errors) surfaced unconditionally so system alerts are never buried.
    pub notices: Vec<TimelineItemView>,
    /// Context compaction notices preserved in chronological turn context.
    #[serde(default)]
    pub compactions: Vec<TurnCompactionItemView>,
    /// Chronological segments used while the turn has not yet reached a terminal reply (or when unfolded).
    pub live_segments: Vec<TurnLiveSegmentView>,
    /// Deduplicated per-file diff stats touched during this turn.
    pub turn_diffs: Vec<TurnFileDiffSummaryView>,
    /// Whether any tool call in this turn failed or was denied.
    pub has_error: bool,
    /// Whether the turn ended on an unrecovered tool failure/denial without subsequent success.
    pub has_unrecovered_error: bool,
    /// Whether any tool call or message in this turn is currently in flight.
    pub has_active_item: bool,
    /// Epoch milliseconds when this turn began (user prompt or first body item).
    pub started_at_ms: Option<i64>,
    /// Epoch milliseconds when this turn completed (or latest body event timestamp).
    pub completed_at_ms: Option<i64>,
    /// Latest timestamp across all events/items in this turn (including thinking updates).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_activity_ms: Option<i64>,
    /// Latest timestamp of non-thinking visible progress (`ToolCall` or `AssistantMessage`),
    /// falling back to the turn opener timestamp (`started_at_ms`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_visible_progress_ms: Option<i64>,
    /// Authoritative epoch-millisecond start anchor for trailing active `Thinking…` / `Working…`
    /// indicators on this turn. Uses `started_at_ms` ONLY when the turn has an explicit opener
    /// (`user_prompt`/`agent_message`) and no prior settled reply/wakeup boundary; otherwise
    /// falls back to `latest_activity_ms` so 300-event tail slices never display `19h 25m`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trailing_activity_started_at_ms: Option<i64>,
    /// Deterministic folding and trailing-failure hints aligned with Desktop `stage-step-group.tsx`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fold_hint: Option<TurnFoldHintView>,
    /// Chronological display segments with `AgentMessageVisibility::Hidden` suppressed and
    /// newly-adjacent `StepGroup`s coalesced (each carrying its own `work_ordinal` & `fold_hint`).
    /// Omitted (`None`) when identical to `live_segments` to keep zero extra payload on normal turns.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_segments: Option<Vec<TurnLiveSegmentView>>,
    /// Authoritative Desktop-parity verdict: whether this turn has visible assistant/step body
    /// content eligible for a `TurnFooter` (false for compaction markers, prompt-only turns, or
    /// turns containing only hidden wakeups/callbacks).
    #[serde(default)]
    pub has_visible_body: bool,
    /// Inclusive maximum timeline `seq` across the turn so forking preserves replies & tool output.
    #[serde(default)]
    pub fork_up_to_seq: Option<u64>,
    /// Trimmed copyable assistant synthesis reply text for `TurnFooter` Copy button.
    #[serde(default)]
    pub footer_reply_text: Option<String>,
    /// Best resolved work duration in milliseconds (`>= 1000`) across turn/step-group timing.
    #[serde(default)]
    pub effective_work_duration_ms: Option<i64>,
    /// Monotonic per-turn revision stamped by `CachedAgentStage` (`0` when unstamped) so FFI
    /// clients short-circuit deep `StageTurnView` equality checks in O(1).
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub turn_revision: u64,
}

/// Controls outbound projection cloning from cached `Arc<StageTurnView>` entries so FFI and Tauri
/// bridges never allocate duplicate `folded_steps` or `terminal_reply.blocks` trees only to drop
/// them before serialization.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StageTurnCloneMode {
    /// Clone all fields verbatim (canonical Rust API & full-inspection contract).
    Full,
    /// Desktop Tauri IPC mode: when `!is_compaction_command && !live_segments.is_empty()`, omits
    /// duplicate `folded_steps` and strips `blocks` from `terminal_reply` while keeping
    /// `terminal_reply` metadata (`seq`, `item_id`, `text`, `streaming`, `timestamp_ms`) intact.
    DesktopSegmented,
    /// Mobile / HarmonyOS FFI mode: when `live_segments` or `display_segments` is non-empty, omits
    /// duplicate `folded_steps` and `terminal_reply` completely (matching `FfiStageTurn::from` and
    /// `compact_stage_turn_for_ohos`).
    MobileSegmented,
}

impl StageTurnView {
    fn clone_terminal_reply_metadata_only(item: &TimelineItemView) -> TimelineItemView {
        match item {
            TimelineItemView::AssistantMessage {
                seq,
                turn_id,
                item_id,
                text,
                streaming,
                timestamp_ms,
                ..
            } => TimelineItemView::AssistantMessage {
                seq: *seq,
                turn_id: turn_id.clone(),
                item_id: item_id.clone(),
                text: text.clone(),
                streaming: *streaming,
                blocks: Vec::new(),
                timestamp_ms: *timestamp_ms,
            },
            other => other.clone(),
        }
    }

    /// Clone this turn with `turn_index` stamped, skipping deep heap allocations for redundant
    /// legacy projections according to `mode`.
    pub fn clone_indexed_with_mode(&self, turn_index: u32, mode: StageTurnCloneMode) -> Self {
        let (folded_steps, terminal_reply) = match mode {
            StageTurnCloneMode::Full => (self.folded_steps.clone(), self.terminal_reply.clone()),
            StageTurnCloneMode::DesktopSegmented => {
                if !self.is_compaction_command && !self.live_segments.is_empty() {
                    (
                        Vec::new(),
                        self.terminal_reply
                            .as_ref()
                            .map(Self::clone_terminal_reply_metadata_only),
                    )
                } else {
                    (self.folded_steps.clone(), self.terminal_reply.clone())
                }
            }
            StageTurnCloneMode::MobileSegmented => {
                let has_segments = !self.live_segments.is_empty()
                    || self
                        .display_segments
                        .as_ref()
                        .is_some_and(|ds| !ds.is_empty());
                if has_segments {
                    (Vec::new(), None)
                } else {
                    (self.folded_steps.clone(), self.terminal_reply.clone())
                }
            }
        };

        Self {
            key: self.key.clone(),
            turn_index,
            anchor_seq: self.anchor_seq,
            user_prompt: self.user_prompt.clone(),
            agent_message: self.agent_message.clone(),
            is_compaction_command: self.is_compaction_command,
            folded_steps,
            work_counts: self.work_counts.clone(),
            work_summary_clauses: self.work_summary_clauses.clone(),
            work_summary_label: self.work_summary_label.clone(),
            work_summary_live_label: self.work_summary_live_label.clone(),
            work_summary_live_detail: self.work_summary_live_detail.clone(),
            work_summary_includes_failure: self.work_summary_includes_failure,
            thought_duration_ms: self.thought_duration_ms,
            work_duration_ms: self.work_duration_ms,
            turn_duration_ms: self.turn_duration_ms,
            terminal_reply,
            last_assistant_reply: self.last_assistant_reply.clone(),
            notices: self.notices.clone(),
            compactions: self.compactions.clone(),
            live_segments: self.live_segments.clone(),
            turn_diffs: self.turn_diffs.clone(),
            has_error: self.has_error,
            has_unrecovered_error: self.has_unrecovered_error,
            has_active_item: self.has_active_item,
            started_at_ms: self.started_at_ms,
            completed_at_ms: self.completed_at_ms,
            latest_activity_ms: self.latest_activity_ms,
            latest_visible_progress_ms: self.latest_visible_progress_ms,
            trailing_activity_started_at_ms: self.trailing_activity_started_at_ms,
            fold_hint: self.fold_hint.clone(),
            display_segments: self.display_segments.clone(),
            has_visible_body: self.has_visible_body,
            fork_up_to_seq: self.fork_up_to_seq,
            footer_reply_text: self.footer_reply_text.clone(),
            effective_work_duration_ms: self.effective_work_duration_ms,
            turn_revision: self.turn_revision,
        }
    }

    /// Clone only the mutated trailing segment suffix (`live_segments[keep_live_prefix..]`,
    /// `display_segments[keep_display_prefix..]`) and updated scalar summary/duration fields for
    /// 30Hz streaming deltas on long multi-step turns, eliding already-settled prefix step groups.
    pub fn clone_tail_patched_with_mode(
        &self,
        turn_index: u32,
        keep_live_prefix: usize,
        keep_display_prefix: Option<usize>,
        preserve_opening_items: bool,
        mode: StageTurnCloneMode,
    ) -> Self {
        let live_slice = self
            .live_segments
            .get(keep_live_prefix..)
            .unwrap_or(&[])
            .to_vec();
        let display_slice = match (&self.display_segments, keep_display_prefix) {
            (Some(ds), Some(k)) => Some(ds.get(k..).unwrap_or(&[]).to_vec()),
            (Some(ds), None) => Some(ds.clone()),
            (None, _) => None,
        };
        let terminal_reply = match mode {
            StageTurnCloneMode::Full => self.terminal_reply.clone(),
            StageTurnCloneMode::DesktopSegmented => self
                .terminal_reply
                .as_ref()
                .map(Self::clone_terminal_reply_metadata_only),
            StageTurnCloneMode::MobileSegmented => None,
        };
        Self {
            key: self.key.clone(),
            turn_index,
            anchor_seq: self.anchor_seq,
            user_prompt: if preserve_opening_items {
                None
            } else {
                self.user_prompt.clone()
            },
            agent_message: if preserve_opening_items {
                None
            } else {
                self.agent_message.clone()
            },
            is_compaction_command: self.is_compaction_command,
            folded_steps: Vec::new(),
            work_counts: self.work_counts.clone(),
            work_summary_clauses: self.work_summary_clauses.clone(),
            work_summary_label: self.work_summary_label.clone(),
            work_summary_live_label: self.work_summary_live_label.clone(),
            work_summary_live_detail: self.work_summary_live_detail.clone(),
            work_summary_includes_failure: self.work_summary_includes_failure,
            thought_duration_ms: self.thought_duration_ms,
            work_duration_ms: self.work_duration_ms,
            turn_duration_ms: self.turn_duration_ms,
            terminal_reply,
            last_assistant_reply: self.last_assistant_reply.clone(),
            notices: self.notices.clone(),
            compactions: self.compactions.clone(),
            live_segments: live_slice,
            turn_diffs: self.turn_diffs.clone(),
            has_error: self.has_error,
            has_unrecovered_error: self.has_unrecovered_error,
            has_active_item: self.has_active_item,
            started_at_ms: self.started_at_ms,
            completed_at_ms: self.completed_at_ms,
            latest_activity_ms: self.latest_activity_ms,
            latest_visible_progress_ms: self.latest_visible_progress_ms,
            trailing_activity_started_at_ms: self.trailing_activity_started_at_ms,
            fold_hint: self.fold_hint.clone(),
            display_segments: display_slice,
            has_visible_body: self.has_visible_body,
            fork_up_to_seq: self.fork_up_to_seq,
            footer_reply_text: self.footer_reply_text.clone(),
            effective_work_duration_ms: self.effective_work_duration_ms,
            turn_revision: self.turn_revision,
        }
    }

    /// In-place Desktop IPC compaction for freshly projected turns (e.g. `provider_subagent_turns`).
    pub fn compact_for_desktop_ipc(&mut self) {
        if !self.is_compaction_command && !self.live_segments.is_empty() {
            self.folded_steps.clear();
            if let Some(TimelineItemView::AssistantMessage { blocks, .. }) =
                &mut self.terminal_reply
            {
                blocks.clear();
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionTouchedFileAction {
    Created,
    Edited,
    Read,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionTouchedFileView {
    pub path: String,
    pub display_path: String,
    /// Minimal unique trailing path label disambiguating colliding basenames (e.g. `a/mod.rs` vs `b/mod.rs`).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub short_label: String,
    pub action: SessionTouchedFileAction,
    pub additions: u32,
    pub deletions: u32,
    pub last_seq: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionBackgroundTaskKind {
    Shell,
    Wakeup,
    Queued,
    Timer,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionBackgroundTaskStatus {
    Running,
    Queued,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionBackgroundTaskView {
    pub id: String,
    pub kind: SessionBackgroundTaskKind,
    pub title: String,
    pub subtitle: String,
    pub status: SessionBackgroundTaskStatus,
    pub started_at_ms: Option<i64>,
    pub command: Option<String>,
    pub output_preview: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionSubagentEntryView {
    pub id: String,
    pub role: String,
    pub prompt_preview: String,
    pub status: ToolCallStatus,
    pub child_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_subagent_id: Option<String>,
    pub last_seq: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_host_id: Option<String>,
    #[serde(default)]
    pub depth: u32,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub lineage: Vec<SubagentLineageStepView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_slug: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<orbit_protocol::ProviderKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionPullRequestView {
    pub url: String,
    pub number: u64,
    pub repo: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub last_seq: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionLinkView {
    pub url: String,
    pub label: String,
    pub host: String,
    pub last_seq: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionPlanStepStatus {
    Pending,
    InProgress,
    Completed,
    Skipped,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionPlanStepView {
    pub id: String,
    pub title: String,
    pub status: SessionPlanStepStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_form: Option<String>,
    pub updated_seq: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionInsightsView {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub outline_prompts: Vec<SessionOutlinePromptView>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub plan_steps: Vec<SessionPlanStepView>,
    pub touched_files: Vec<SessionTouchedFileView>,
    pub background_tasks: Vec<SessionBackgroundTaskView>,
    pub subagents: Vec<SessionSubagentEntryView>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ancestor_lineage: Vec<SubagentLineageStepView>,
    pub detected_local_urls: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pull_requests: Vec<SessionPullRequestView>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub detected_links: Vec<SessionLinkView>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionOutlinePromptView {
    pub seq: u64,
    pub preview: String,
}

impl From<TimelineOutlinePrompt> for SessionOutlinePromptView {
    fn from(prompt: TimelineOutlinePrompt) -> Self {
        Self {
            seq: prompt.seq,
            preview: prompt.preview,
        }
    }
}

fn managed_subagent_tool_status(agent: &AgentCardView) -> ToolCallStatus {
    if agent.is_awaiting_permission
        || matches!(
            agent.status,
            orbit_protocol::AgentStatus::AwaitingPermission { .. }
        )
    {
        ToolCallStatus::Running
    } else if matches!(agent.status, orbit_protocol::AgentStatus::Error { .. }) {
        ToolCallStatus::Failed
    } else if matches!(agent.status, orbit_protocol::AgentStatus::Closed) {
        ToolCallStatus::Completed
    } else if agent.is_session_in_flight() {
        ToolCallStatus::Running
    } else if contains_ascii_case_insensitive(&agent.status_label, "error")
        || contains_ascii_case_insensitive(&agent.status_label, "fail")
    {
        ToolCallStatus::Failed
    } else {
        ToolCallStatus::Completed
    }
}

impl SessionInsightsView {
    pub fn merge_outline(&mut self, full: &[TimelineOutlinePrompt]) {
        if full.is_empty() {
            return;
        }
        // The catchup snapshot is authoritative for overlaps with a cached replica page.
        let loaded = std::mem::take(&mut self.outline_prompts);
        self.outline_prompts = full.iter().cloned().map(Into::into).chain(loaded).collect();
        self.outline_prompts.sort_by_key(|prompt| prompt.seq);
        self.outline_prompts.dedup_by_key(|prompt| prompt.seq);
    }

    /// Removes outline anchors for loaded `AgentMessage` events that were classified as non-visible
    /// in the current session (e.g. `peer_message` items returned in catchup outlines from older
    /// daemons before session-aware filtering).
    pub fn prune_outline_seqs(&mut self, excluded_seqs: &HashSet<u64>) {
        if excluded_seqs.is_empty() {
            return;
        }
        self.outline_prompts
            .retain(|prompt| !excluded_seqs.contains(&prompt.seq));
    }
}

/// Collects sequence numbers of loaded `AgentMessage` items whose visibility is not
/// `DirectPromptBubble`, so stale daemon catchup outlines never re-introduce hidden peer chatter
/// onto the chat outline rail.
pub fn collect_hidden_agent_message_seqs<T: std::borrow::Borrow<TimelineItemView>>(
    items: &[T],
) -> HashSet<u64> {
    items
        .iter()
        .filter_map(|entry| match entry.borrow() {
            TimelineItemView::AgentMessage {
                seq, visibility, ..
            } if *seq > 0 && *visibility != AgentMessageVisibility::DirectPromptBubble => {
                Some(*seq)
            }
            _ => None,
        })
        .collect()
}

impl SessionInsightsView {
    /// Enrich `subagents` and `ancestor_lineage` with cycle-safe, depth-bounded (max depth 8)
    /// recursive multi-level lineage across all connected hosts in the fleet.
    pub fn apply_fleet_subagent_lineage(
        &mut self,
        root_host_id: &str,
        root_agent_id: &str,
        root_title: &str,
        fleet_nodes: &[FleetAgentNodeRef],
    ) {
        let mut by_host = HashMap::with_capacity(fleet_nodes.len());
        let mut unique_by_id = HashMap::with_capacity(fleet_nodes.len());
        for node in fleet_nodes {
            let id = node.agent.agent_id.as_str();
            by_host.insert((node.host_id.as_str(), id), node);
            unique_by_id
                .entry(id)
                .and_modify(|n| *n = None)
                .or_insert(Some(node));
        }
        self.ancestor_lineage =
            crate::subagents::ancestor_lineage_by_key(root_host_id, root_agent_id, &by_host);
        let root_node_opt = by_host.get(&(root_host_id, root_agent_id));
        let resolve_child = |entry: &SessionSubagentEntryView| {
            let id = entry.child_agent_id.as_deref()?;
            if let Some(host) = entry.host_id.as_deref() {
                return by_host.get(&(host, id)).copied();
            }
            // Initial insights include local children and tool calls without host metadata.
            // Prefer a direct local child. Never guess between ambiguous remote identities.
            by_host
                .get(&(root_host_id, id))
                .copied()
                .filter(|n| {
                    n.agent.parent_agent_id.as_deref() == Some(root_agent_id)
                        && n.agent
                            .parent_host_id
                            .as_deref()
                            .is_none_or(|h| h.is_empty() || h == root_host_id)
                })
                .or_else(|| unique_by_id.get(id).copied().flatten())
        };
        let root_foreground_settled = root_node_opt.is_some_and(|n| {
            !n.agent.is_foreground_running
                && !(n.agent.is_running
                    && !n.agent.is_background_waiting
                    && !n.agent.has_background_tasks)
                && !n.agent.is_awaiting_permission
        });
        let root_no_running_subagents = root_foreground_settled
            && root_node_opt.is_some_and(|n| !n.agent.has_running_subagents);
        let reconcile_unclaimed = |entry: &mut SessionSubagentEntryView| {
            if entry.depth == 0 {
                entry.depth = 1;
            }
            let Some(cid) = entry.child_agent_id.as_deref() else {
                if entry.provider_subagent_id.is_none()
                    && entry.status == ToolCallStatus::Running
                    && root_foreground_settled
                {
                    entry.status = ToolCallStatus::Completed;
                }
                return;
            };
            if let Some(node) = resolve_child(entry) {
                if node.agent.archived_at_rfc3339.is_some() {
                    if entry.status == ToolCallStatus::Running {
                        entry.status =
                            if contains_ascii_case_insensitive(&node.agent.status_label, "error") {
                                ToolCallStatus::Failed
                            } else {
                                ToolCallStatus::Completed
                            };
                    }
                } else {
                    entry.status = managed_subagent_tool_status(&node.agent);
                    if entry.host_id.is_none() {
                        entry.host_id = Some(node.host_id.clone());
                    }
                    if entry.host_name.is_none() {
                        entry.host_name = Some(node.host_name.clone());
                    }
                    entry.provider = Some(node.agent.provider);
                    if node.agent.model.is_some() {
                        entry.model = node.agent.model.clone();
                    }
                    if let Ok(dt) =
                        chrono::DateTime::parse_from_rfc3339(&node.agent.updated_at_rfc3339)
                    {
                        entry.updated_at_ms = Some(dt.timestamp_millis());
                    }
                }
            } else if root_no_running_subagents
                && cid.starts_with("ag_")
                && entry.status == ToolCallStatus::Running
            {
                // Managed child was archived or deleted before snapshot and parent is settled.
                entry.status = ToolCallStatus::Completed;
            }
        };
        let descendants =
            collect_descendant_subagents(root_host_id, root_agent_id, root_title, fleet_nodes);
        if descendants.is_empty() {
            for entry in &mut self.subagents {
                reconcile_unclaimed(entry);
            }
            assign_subagent_entry_avatars(&mut self.subagents);
            return;
        }

        let mut existing_by_child = HashMap::new();
        let mut leftover = Vec::new();
        for mut entry in std::mem::take(&mut self.subagents) {
            if let Some(node) = resolve_child(&entry) {
                existing_by_child
                    .insert((node.host_id.clone(), node.agent.agent_id.clone()), entry);
            } else {
                if entry.child_agent_id.is_some() {
                    reconcile_unclaimed(&mut entry);
                } else if entry.depth == 0 {
                    entry.depth = 1;
                }
                leftover.push(entry);
            }
        }

        let mut ordered_managed = Vec::with_capacity(descendants.len());
        for desc in descendants {
            let status = managed_subagent_tool_status(&desc.agent);
            let key = (desc.host_id, desc.agent.agent_id);
            let existing = existing_by_child.remove(&key);
            let (host_id, cid) = key;
            if let Some(mut existing) = existing {
                existing.status = status;
                existing.host_id = Some(host_id);
                existing.host_name = Some(desc.host_name);
                existing.parent_agent_id = Some(desc.parent_agent_id);
                existing.parent_host_id = Some(desc.parent_host_id);
                existing.depth = desc.depth;
                existing.lineage = desc.lineage;
                existing.provider = Some(desc.agent.provider);
                if desc.agent.model.is_some() {
                    existing.model = desc.agent.model.clone();
                }
                if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(&desc.agent.updated_at_rfc3339)
                {
                    existing.updated_at_ms = Some(dt.timestamp_millis());
                }
                if is_generic_subagent_role(&existing.role) {
                    existing.role = resolve_subagent_display_role(
                        &desc.agent.title,
                        desc.agent
                            .task_summary
                            .as_deref()
                            .or((!existing.prompt_preview.is_empty())
                                .then_some(existing.prompt_preview.as_str())),
                    );
                }
                ordered_managed.push(existing);
            } else {
                ordered_managed.push(SessionSubagentEntryView {
                    id: cid.clone(),
                    role: resolve_subagent_display_role(
                        &desc.agent.title,
                        desc.agent.task_summary.as_deref(),
                    ),
                    prompt_preview: desc
                        .agent
                        .task_summary
                        .clone()
                        .unwrap_or_else(|| desc.agent.status_label.clone()),
                    status,
                    child_agent_id: Some(cid),
                    provider_subagent_id: None,
                    last_seq: desc.agent.latest_seq,
                    host_id: Some(host_id),
                    host_name: Some(desc.host_name),
                    parent_agent_id: Some(desc.parent_agent_id),
                    parent_host_id: Some(desc.parent_host_id),
                    depth: desc.depth,
                    lineage: desc.lineage,
                    avatar_slug: None,
                    provider: Some(desc.agent.provider),
                    model: desc.agent.model.clone(),
                    updated_at_ms: chrono::DateTime::parse_from_rfc3339(
                        &desc.agent.updated_at_rfc3339,
                    )
                    .ok()
                    .map(|dt| dt.timestamp_millis()),
                });
            }
        }

        // Preserve any remaining timeline-dispatched entries (e.g. peers or historical children)
        for mut entry in existing_by_child.into_values() {
            reconcile_unclaimed(&mut entry);
            leftover.push(entry);
        }
        leftover.sort_by(|a, b| {
            let a_run = u8::from(a.status == ToolCallStatus::Running);
            let b_run = u8::from(b.status == ToolCallStatus::Running);
            let a_ts = a.updated_at_ms.unwrap_or(0);
            let b_ts = b.updated_at_ms.unwrap_or(0);
            b_run
                .cmp(&a_run)
                .then_with(|| b_ts.cmp(&a_ts))
                .then_with(|| b.last_seq.cmp(&a.last_seq))
        });

        ordered_managed.extend(leftover);
        assign_subagent_entry_avatars(&mut ordered_managed);
        self.subagents = ordered_managed;
    }
}

fn assign_subagent_entry_avatars(entries: &mut [SessionSubagentEntryView]) {
    if entries.is_empty() {
        return;
    }
    let mut id_counts: HashMap<&str, usize> = HashMap::with_capacity(entries.len());
    for entry in entries.iter() {
        *id_counts.entry(entry.id.as_str()).or_insert(0) += 1;
    }
    let mut used_keys: HashMap<String, usize> = HashMap::with_capacity(entries.len());
    let mut keys: Vec<String> = Vec::with_capacity(entries.len());
    let mut pairs: Vec<(String, String)> = Vec::with_capacity(entries.len());
    for entry in entries.iter() {
        let base_key = if id_counts.get(entry.id.as_str()).copied().unwrap_or(0) <= 1 {
            entry.id.clone()
        } else {
            format!("{}::{}", entry.id, entry.last_seq)
        };
        let occ = used_keys.entry(base_key.clone()).or_insert(0);
        let key = if *occ == 0 {
            base_key
        } else {
            format!("{base_key}#{}", *occ)
        };
        *occ += 1;
        let seed = entry
            .child_agent_id
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                entry
                    .provider_subagent_id
                    .as_deref()
                    .filter(|s| !s.trim().is_empty())
            })
            .unwrap_or(entry.id.as_str())
            .to_string();
        keys.push(key.clone());
        pairs.push((key, seed));
    }
    let assigned = crate::subagents::assign_subagent_avatars(&pairs);
    for (entry, key) in entries.iter_mut().zip(keys.iter()) {
        if let Some(slug) = assigned.get(key) {
            entry.avatar_slug = Some(slug.clone());
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingPlanApprovalView {
    pub seq: u64,
    pub request_id: String,
    pub title: String,
    pub plan_markdown: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan_file_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub allowed_prompts: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub blocks: Vec<RichBlockView>,
    #[serde(default)]
    pub timestamp_ms: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentStageView {
    pub revision: u64,
    pub host_id: String,
    pub agent: Option<AgentCardView>,
    pub turns: Vec<StageTurnView>,
    pub pending_permissions: Vec<TimelineItemView>,
    pub pending_questions: Vec<TimelineItemView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_plan_approval: Option<PendingPlanApprovalView>,
    pub session_turn_diffs: Vec<DiffFileView>,
    #[serde(default)]
    pub insights: SessionInsightsView,
    pub latest_seq: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StageTailSegmentPatchView {
    pub turn_key: String,
    pub keep_live_prefix: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keep_display_prefix: Option<u32>,
    #[serde(default)]
    pub preserve_opening_items: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentStageDeltaView {
    pub revision: u64,
    pub host_id: String,
    pub agent: Option<AgentCardView>,
    pub replace_from_turn_index: u32,
    #[serde(default)]
    pub window_start_turn_index: u32,
    pub changed_turns: Vec<StageTurnView>,
    pub total_turn_count: u32,
    pub pending_permissions: Vec<TimelineItemView>,
    pub pending_questions: Vec<TimelineItemView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_plan_approval: Option<PendingPlanApprovalView>,
    pub session_turn_diffs: Vec<DiffFileView>,
    #[serde(default)]
    pub insights: SessionInsightsView,
    pub latest_seq: u64,
    #[serde(default)]
    pub reset: bool,
    #[serde(default)]
    pub aux_revision: u64,
    #[serde(default)]
    pub aux_unchanged: bool,
    #[serde(default)]
    pub has_older_turns: bool,
    #[serde(default)]
    pub has_older_history: bool,
    #[serde(default)]
    pub oldest_loaded_seq: u64,
    /// Authoritative key of the currently active (streaming/running/awaiting-gate) turn, or `None`.
    /// Computed centrally so Desktop, iOS, Android, and HarmonyOS never flicker `TurnFooter`.
    #[serde(default)]
    pub active_turn_key: Option<String>,
    /// Present when `changed_turns` contains a single tail-patched turn whose settled prefix
    /// segments (`0..keep_live_prefix`) and opening items were elided for O(delta) streaming.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tail_segment_patch: Option<StageTailSegmentPatchView>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentStagePrependDeltaView {
    pub revision: u64,
    pub host_id: String,
    pub agent: Option<AgentCardView>,
    /// True when the client's head anchor was not found or the timeline rewound/reset;
    /// callers should fall back to standard `agent_stage_delta_by_request`.
    pub fallback_full: bool,
    /// Number of existing leading turns (`0` or `1`) in the client's array replaced by `prepended_turns`.
    pub replace_head_count: u32,
    /// Newly prepended older turns (plus the updated boundary turn when `replace_head_count > 0`).
    pub prepended_turns: Vec<StageTurnView>,
    /// Post-prepend turn index where optional concurrent tail edits begin (`== total_turn_count` when empty).
    pub tail_replace_from_turn_index: u32,
    pub tail_changed_turns: Vec<StageTurnView>,
    pub total_turn_count: u32,
    pub window_start_turn_index: u32,
    pub has_older_turns: bool,
    pub has_older_history: bool,
    pub oldest_loaded_seq: u64,
    pub latest_seq: u64,
    pub aux_revision: u64,
    pub aux_unchanged: bool,
    pub pending_permissions: Vec<TimelineItemView>,
    pub pending_questions: Vec<TimelineItemView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_plan_approval: Option<PendingPlanApprovalView>,
    pub session_turn_diffs: Vec<DiffFileView>,
    #[serde(default)]
    pub insights: SessionInsightsView,
    #[serde(default)]
    pub active_turn_key: Option<String>,
}

mod activity_wave;
mod envelopes;
mod insights;
#[cfg(test)]
mod tests;
mod tool_describe;
mod turns;

pub use activity_wave::{
    MAX_STAGE_ACTIVITY_HINT_CHARS, StageActivityBackgroundTaskInput, StageActivityWaveInput,
    StageActivityWavePartKind, StageActivityWavePartView, StageActivityWavePrimarySection,
    StageActivityWaveTone, StageActivityWaveView, disambiguate_file_paths,
    disambiguate_touched_file_labels, format_concise_task_hint, is_synthetic_timer_wakeup_task,
    parse_synthetic_timer_wakeup_count, summarize_stage_activity_wave,
};

pub use envelopes::{
    AgentMessageRenderContext, OrbitSystemEnvelopeMeta, classify_agent_message,
    classify_agent_message_in_session, clean_user_prompt_presentation,
    clean_user_prompt_presentation_with_badges, extract_clean_agent_message_body,
    parse_orbit_system_envelope_meta,
};
#[cfg(feature = "app-core")]
pub(crate) use insights::derive_session_insights_borrowed;
pub use insights::{
    build_side_question_context_summary, derive_session_insights, summarize_background_task_title,
};
pub use tool_describe::{
    ParsedGenericToolName, SearchSubkind, basename_of_path, classify_search_tool,
    describe_tool_detail, describe_tool_step, extract_thinking_headline, format_duration_compact,
    format_thought_summary_label, is_file_create_detail, parse_generic_tool_name,
    stable_timeline_item_key, strip_workspace_prefix, summarize_work_items, timeline_item_seq,
    timeline_item_timestamp_ms,
};
pub use turns::{
    SlicedStageTurns, collect_stage_auxiliary_state, compute_turn_fold_hint,
    find_trailing_unrecovered_failure_start, is_hidden_wakeup_label,
    is_promoted_state_change_milestone, is_waiting_wakeup_label, process_timeline_for_stage,
    process_timeline_turns_slice, process_timeline_turns_slice_with_options,
    resolve_active_turn_key, settle_timeline_items_for_finished_session,
};
#[cfg(feature = "app-core")]
pub(crate) use turns::{
    collect_stage_auxiliary_state_borrowed, process_timeline_turns_slice_borrowed,
    resolve_active_turn_key_borrowed,
};
