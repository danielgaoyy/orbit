//! Semantic conversation turn coalescing, tool step descriptors, thinking headline extraction,
//! session insights derivation, and work-summary bucketing shared across Desktop, iOS (SwiftUI),
//! Android (Compose), and HarmonyOS (ArkUI V2).

use std::collections::{HashMap, HashSet};

use orbit_protocol::{
    AgentMessageKind, GitStatusSnapshot, ProviderSubagentDescriptor, ProviderSubagentStatus,
    TimelineOutlinePrompt, ToolCallDetail, ToolCallStatus,
};
use serde::{Deserialize, Serialize};

use crate::render::{DiffFileView, RichBlockView, parse_markdown_blocks};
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkSummaryResultView {
    pub counts: TurnWorkCountsView,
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

#[derive(Debug, Clone, Serialize, Deserialize)]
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

#[derive(Debug, Clone, Serialize, Deserialize)]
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

    /// Enrich `subagents` and `ancestor_lineage` with cycle-safe, depth-bounded (max depth 8)
    /// recursive multi-level lineage across all connected hosts in the fleet.
    pub fn apply_fleet_subagent_lineage(
        &mut self,
        root_host_id: &str,
        root_agent_id: &str,
        root_title: &str,
        fleet_nodes: &[FleetAgentNodeRef],
    ) {
        self.ancestor_lineage = collect_ancestor_lineage(root_host_id, root_agent_id, fleet_nodes);
        let fleet_by_id: HashMap<&str, &FleetAgentNodeRef> = fleet_nodes
            .iter()
            .map(|n| (n.agent.agent_id.as_str(), n))
            .collect();
        let root_node_opt = fleet_nodes
            .iter()
            .find(|n| n.host_id == root_host_id && n.agent.agent_id == root_agent_id);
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
            if let Some(node) = fleet_by_id.get(cid) {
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

        let mut existing_by_child_id: HashMap<String, SessionSubagentEntryView> = HashMap::new();
        let mut non_managed: Vec<SessionSubagentEntryView> = Vec::new();
        for mut entry in std::mem::take(&mut self.subagents) {
            if entry.depth == 0 {
                entry.depth = 1;
            }
            if let Some(ref cid) = entry.child_agent_id {
                existing_by_child_id.insert(cid.clone(), entry);
            } else {
                non_managed.push(entry);
            }
        }

        let mut ordered_managed: Vec<SessionSubagentEntryView> =
            Vec::with_capacity(descendants.len());
        let mut claimed_child_ids: HashSet<String> = HashSet::new();

        for desc in descendants {
            let cid = desc.agent.agent_id.clone();
            claimed_child_ids.insert(cid.clone());
            let status = managed_subagent_tool_status(&desc.agent);

            if let Some(mut existing) = existing_by_child_id.remove(&cid) {
                existing.status = status;
                existing.host_id = Some(desc.host_id);
                existing.host_name = Some(desc.host_name);
                existing.parent_agent_id = Some(desc.parent_agent_id);
                existing.parent_host_id = Some(desc.parent_host_id);
                existing.depth = desc.depth;
                existing.lineage = desc.lineage;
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
                    host_id: Some(desc.host_id),
                    host_name: Some(desc.host_name),
                    parent_agent_id: Some(desc.parent_agent_id),
                    parent_host_id: Some(desc.parent_host_id),
                    depth: desc.depth,
                    lineage: desc.lineage,
                    avatar_slug: None,
                });
            }
        }

        // Preserve any remaining timeline-dispatched entries (e.g. peers or historical children)
        let mut leftover: Vec<SessionSubagentEntryView> = existing_by_child_id
            .into_iter()
            .filter(|(cid, _)| !claimed_child_ids.contains(cid))
            .map(|(_, mut v)| {
                reconcile_unclaimed(&mut v);
                v
            })
            .chain(non_managed)
            .collect();
        leftover.sort_by(|a, b| {
            let a_run = u8::from(a.status == ToolCallStatus::Running);
            let b_run = u8::from(b.status == ToolCallStatus::Running);
            b_run.cmp(&a_run).then_with(|| b.last_seq.cmp(&a.last_seq))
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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedGenericToolName {
    pub server_name: Option<String>,
    pub action_label: String,
    pub display_label: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SearchSubkind {
    Web,
    Glob,
    Grep,
}

pub fn timeline_item_seq(item: &TimelineItemView) -> u64 {
    match item {
        TimelineItemView::UserPrompt { seq, .. }
        | TimelineItemView::AgentMessage { seq, .. }
        | TimelineItemView::AssistantThinking { seq, .. }
        | TimelineItemView::AssistantMessage { seq, .. }
        | TimelineItemView::ToolCall { seq, .. }
        | TimelineItemView::PermissionRequest { seq, .. }
        | TimelineItemView::QuestionRequest { seq, .. }
        | TimelineItemView::Notice { seq, .. } => *seq,
    }
}

/// Returns a rendering key that stays invariant as a coalesced streaming item's `seq` advances.
pub fn stable_timeline_item_key(item: &TimelineItemView) -> String {
    match item {
        TimelineItemView::UserPrompt {
            message_id, seq, ..
        } => {
            if !message_id.is_empty() {
                format!("prompt-{message_id}")
            } else {
                format!("prompt-seq-{seq}")
            }
        }
        TimelineItemView::AgentMessage {
            message_id, seq, ..
        } => {
            if !message_id.is_empty() {
                format!("am-{message_id}")
            } else {
                format!("am-seq-{seq}")
            }
        }
        TimelineItemView::AssistantThinking { item_id, seq, .. } => {
            if !item_id.is_empty() {
                format!("think-{item_id}")
            } else {
                format!("think-seq-{seq}")
            }
        }
        TimelineItemView::AssistantMessage { item_id, seq, .. } => {
            if !item_id.is_empty() {
                format!("msg-{item_id}")
            } else {
                format!("msg-seq-{seq}")
            }
        }
        TimelineItemView::ToolCall { call_id, seq, .. } => {
            if !call_id.is_empty() {
                format!("tool-{call_id}")
            } else {
                format!("tool-seq-{seq}")
            }
        }
        TimelineItemView::PermissionRequest {
            request_id, seq, ..
        } => {
            if !request_id.is_empty() {
                format!("perm-{request_id}")
            } else {
                format!("perm-seq-{seq}")
            }
        }
        TimelineItemView::QuestionRequest {
            request_id, seq, ..
        } => {
            if !request_id.is_empty() {
                format!("q-{request_id}")
            } else {
                format!("q-seq-{seq}")
            }
        }
        TimelineItemView::Notice { seq, .. } => format!("notice-{seq}"),
    }
}

pub fn timeline_item_timestamp_ms(item: &TimelineItemView) -> Option<i64> {
    let raw = match item {
        TimelineItemView::UserPrompt { timestamp_ms, .. }
        | TimelineItemView::AgentMessage { timestamp_ms, .. }
        | TimelineItemView::AssistantThinking { timestamp_ms, .. }
        | TimelineItemView::AssistantMessage { timestamp_ms, .. }
        | TimelineItemView::ToolCall { timestamp_ms, .. }
        | TimelineItemView::PermissionRequest { timestamp_ms, .. }
        | TimelineItemView::QuestionRequest { timestamp_ms, .. }
        | TimelineItemView::Notice { timestamp_ms, .. } => *timestamp_ms,
    };
    raw.filter(|ts| *ts > 0)
}

pub fn strip_workspace_prefix(file_path: &str, cwd: Option<&str>) -> String {
    if file_path.is_empty() {
        return String::new();
    }
    let Some(raw_cwd) = cwd else {
        return file_path.to_string();
    };
    let clean_cwd = raw_cwd.trim_end_matches('/');
    if !clean_cwd.is_empty()
        && clean_cwd != "~"
        && let Some(rest) = file_path.strip_prefix(clean_cwd)
        && let Some(rel) = rest.strip_prefix('/')
    {
        return rel.to_string();
    }
    if raw_cwd.contains('\\')
        || file_path.contains('\\')
        || crate::sidebar::is_windows_style_path(raw_cwd)
        || crate::sidebar::is_windows_style_path(file_path)
    {
        let norm_cwd = crate::sidebar::normalize_project_path(raw_cwd);
        let norm_file = if crate::sidebar::is_windows_style_path(file_path) {
            crate::viewmodel::normalize_cwd_trim(file_path)
        } else {
            crate::viewmodel::collapse_forward_slashes(&file_path.replace('\\', "/"))
                .trim_end_matches('/')
                .to_string()
        };
        if !norm_cwd.is_empty() && norm_cwd != "~" && norm_cwd != "/" && norm_cwd != "//" {
            let trimmed_cwd = norm_cwd.trim_end_matches('/');
            if !trimmed_cwd.is_empty()
                && let Some(rest) = norm_file.strip_prefix(trimmed_cwd)
                && let Some(rel) = rest.strip_prefix('/')
            {
                return rel.to_string();
            }
        }
        if crate::sidebar::is_windows_style_path(raw_cwd)
            || crate::sidebar::is_windows_style_path(file_path)
        {
            return norm_file;
        }
    }
    file_path.to_string()
}

pub fn basename_of_path(file_path: &str) -> String {
    if file_path.is_empty() {
        return String::new();
    }
    let trimmed = file_path.trim_end_matches(['/', '\\']);
    trimmed
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(trimmed)
        .to_string()
}

pub fn format_duration_compact(duration_ms: i64) -> String {
    let total_seconds = ((duration_ms as f64) / 1000.0).round().max(1.0) as i64;
    if total_seconds < 60 {
        return format!("{total_seconds}s");
    }
    let minutes = total_seconds / 60;
    let seconds = total_seconds % 60;
    if minutes >= 60 {
        let hours = minutes / 60;
        let rem_min = minutes % 60;
        if rem_min > 0 {
            format!("{hours}h {rem_min}m")
        } else {
            format!("{hours}h")
        }
    } else if seconds > 0 {
        format!("{minutes}m {seconds}s")
    } else {
        format!("{minutes}m")
    }
}

pub fn format_thought_summary_label(duration_ms: Option<i64>, thought_count: u32) -> String {
    if let Some(ms) = duration_ms {
        let rounded_sec = ((ms as f64) / 1000.0).round() as i64;
        if rounded_sec >= 1 {
            return format!("Thought for {}", format_duration_compact(ms));
        }
    }
    if thought_count > 1 {
        "Thought process".to_string()
    } else {
        "Thought about it".to_string()
    }
}

pub fn extract_thinking_headline(raw_text: &str, prefer_latest: bool) -> String {
    if raw_text.is_empty() {
        return String::new();
    }
    let mut cleaned_lines: Vec<String> = Vec::new();
    let mut in_fence = false;

    for raw_line in raw_text.lines() {
        let trimmed = raw_line.trim();
        if trimmed.starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence || trimmed.is_empty() {
            continue;
        }

        let mut plain = strip_markdown_line_prefix(trimmed);
        plain = strip_markdown_links(&plain);
        plain = plain
            .chars()
            .filter(|c| !matches!(c, '*' | '_' | '`' | '~'))
            .collect::<String>();
        let collapsed = plain.split_whitespace().collect::<Vec<_>>().join(" ");
        if !collapsed.is_empty() {
            cleaned_lines.push(collapsed);
            if !prefer_latest {
                break;
            }
        }
    }

    let chosen = if prefer_latest {
        cleaned_lines.last().cloned().unwrap_or_default()
    } else {
        cleaned_lines.into_iter().next().unwrap_or_default()
    };

    if chosen.chars().count() > 88 {
        let truncated: String = chosen.chars().take(87).collect();
        format!("{truncated}…")
    } else {
        chosen
    }
}

pub fn parse_generic_tool_name(raw_name: &str) -> ParsedGenericToolName {
    let trimmed = raw_name.trim();
    if trimmed.is_empty() {
        return ParsedGenericToolName {
            server_name: None,
            action_label: "tool".to_string(),
            display_label: "Tool".to_string(),
        };
    }

    if let Some(after_mcp) = trimmed.strip_prefix("mcp__") {
        let parts: Vec<&str> = after_mcp.split("__").filter(|s| !s.is_empty()).collect();
        if parts.len() >= 2 {
            let server_name = format_server_title(parts[0]);
            let action_raw = parts[1..].join(" ");
            let action_label = humanize_identifier(&action_raw).to_lowercase();
            let display_label = format!("{server_name}: {action_label}");
            return ParsedGenericToolName {
                server_name: Some(server_name),
                action_label,
                display_label,
            };
        }
    }

    if let Some(colon_idx) = trimmed.find(':')
        && colon_idx > 0
        && colon_idx < trimmed.len() - 1
    {
        let server_name = format_server_title(&trimmed[..colon_idx]);
        let action_label = humanize_identifier(&trimmed[colon_idx + 1..]).to_lowercase();
        let display_label = format!("{server_name}: {action_label}");
        return ParsedGenericToolName {
            server_name: Some(server_name),
            action_label,
            display_label,
        };
    }

    let humanized = humanize_identifier(trimmed);
    ParsedGenericToolName {
        server_name: None,
        action_label: humanized.to_lowercase(),
        display_label: humanized,
    }
}

pub fn classify_search_tool(query: &str, summary_title: &str) -> SearchSubkind {
    let title_lower = summary_title.trim().to_lowercase();
    let q_trim = query.trim();
    if ["web", "internet", "google", "bing", "url"]
        .iter()
        .any(|w| contains_word(&title_lower, w))
        || starts_with_ignore_ascii_case(q_trim, "http://")
        || starts_with_ignore_ascii_case(q_trim, "https://")
    {
        return SearchSubkind::Web;
    }

    if ["glob", "find files", "file pattern", "list files"]
        .iter()
        .any(|w| contains_word(&title_lower, w))
        || ((q_trim.starts_with("**/") || q_trim.starts_with("*/"))
            && !q_trim.chars().any(char::is_whitespace))
    {
        return SearchSubkind::Glob;
    }

    SearchSubkind::Grep
}

pub fn is_file_create_detail(summary_title: &str, detail: &ToolCallDetail) -> bool {
    let ToolCallDetail::FileEdit { unified_diff, .. } = detail else {
        return false;
    };
    let title_lower = summary_title.trim().to_lowercase();
    for kw in ["create", "created", "write", "wrote"] {
        if let Some(rest) = title_lower.strip_prefix(kw)
            && (rest.is_empty()
                || rest
                    .chars()
                    .next()
                    .is_some_and(|c| !c.is_alphanumeric() && c != '_'))
        {
            return true;
        }
    }
    if let Some(diff) = unified_diff {
        for line in diff.lines() {
            if let Some(after) = line.strip_prefix("---") {
                let trimmed = after.trim_start();
                if trimmed != after && trimmed.starts_with("/dev/null") {
                    return true;
                }
            }
        }
    }
    false
}

pub fn describe_tool_detail(
    status: ToolCallStatus,
    summary_title: &str,
    detail: &ToolCallDetail,
    diff_files: &[DiffFileView],
    cwd: Option<&str>,
) -> ToolStepDescriptorView {
    let is_running = status == ToolCallStatus::Running;
    let is_failed = status == ToolCallStatus::Failed;
    let is_denied = status == ToolCallStatus::Denied;

    let additions: u32 = diff_files.iter().map(|f| f.additions).sum();
    let deletions: u32 = diff_files.iter().map(|f| f.deletions).sum();
    let has_first_diff_lines = diff_files.first().is_some_and(|f| !f.lines.is_empty());

    match detail {
        ToolCallDetail::FileRead {
            path,
            start_line,
            end_line,
        } => {
            let rel_raw = strip_workspace_prefix(path, cwd);
            let target = if rel_raw.is_empty() {
                "file".to_string()
            } else {
                rel_raw
            };
            let secondary_meta = match (start_line, end_line) {
                (Some(s), Some(e)) if *s > 0 && *e > 0 => Some(format!("L{s}–{e}")),
                (Some(s), _) if *s > 0 => Some(format!("from L{s}")),
                _ => None,
            };
            let verb = if is_denied {
                "Declined read"
            } else if is_failed {
                "Couldn’t read"
            } else if is_running {
                "Reading"
            } else {
                "Read"
            };
            ToolStepDescriptorView {
                kind: ToolStepKind::FileRead,
                icon_kind: ToolIconKind::FileRead,
                verb: verb.to_string(),
                target,
                secondary_meta,
                open_path: if path.is_empty() {
                    None
                } else {
                    Some(path.clone())
                },
                additions,
                deletions,
                exit_code: None,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: false,
            }
        }
        ToolCallDetail::FileEdit { path, unified_diff } => {
            let is_create = is_file_create_detail(summary_title, detail);
            let rel_raw = strip_workspace_prefix(path, cwd);
            let target = if rel_raw.is_empty() {
                "file".to_string()
            } else {
                rel_raw
            };
            let verb = if is_denied {
                "Declined edit"
            } else if is_failed {
                if is_create {
                    "Failed to create"
                } else {
                    "Failed to edit"
                }
            } else if is_running {
                if is_create { "Creating" } else { "Editing" }
            } else if is_create {
                "Created"
            } else {
                "Edited"
            };
            ToolStepDescriptorView {
                kind: if is_create {
                    ToolStepKind::FileCreate
                } else {
                    ToolStepKind::FileEdit
                },
                icon_kind: if is_create {
                    ToolIconKind::FileCreate
                } else {
                    ToolIconKind::FileEdit
                },
                verb: verb.to_string(),
                target,
                secondary_meta: None,
                open_path: if path.is_empty() {
                    None
                } else {
                    Some(path.clone())
                },
                additions,
                deletions,
                exit_code: None,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: has_first_diff_lines
                    || unified_diff.as_ref().is_some_and(|u| !u.is_empty()),
            }
        }
        ToolCallDetail::Search { query, scope } => {
            let subkind = classify_search_tool(query, summary_title);
            let verb = match subkind {
                SearchSubkind::Web => {
                    if is_failed {
                        "Failed to search the web"
                    } else if is_running {
                        "Searching the web"
                    } else {
                        "Searched the web"
                    }
                }
                SearchSubkind::Glob => {
                    if is_failed {
                        "Failed to find files"
                    } else if is_running {
                        "Looking for files"
                    } else {
                        "Looked for files"
                    }
                }
                SearchSubkind::Grep => {
                    if is_failed {
                        "Search failed"
                    } else if is_running {
                        "Searching"
                    } else {
                        "Searched"
                    }
                }
            };
            let scope_rel = scope
                .as_deref()
                .map(|s| strip_workspace_prefix(s, cwd))
                .filter(|s| !s.is_empty());
            let search_title_lower = summary_title.trim().to_ascii_lowercase();
            let search_icon = match subkind {
                SearchSubkind::Web => ToolIconKind::Web,
                SearchSubkind::Glob => ToolIconKind::SearchFiles,
                SearchSubkind::Grep => {
                    if search_title_lower.contains("web") || search_title_lower.contains("fetch") {
                        ToolIconKind::Web
                    } else if search_title_lower.contains("glob")
                        || search_title_lower.contains("find_by_name")
                    {
                        ToolIconKind::SearchFiles
                    } else {
                        ToolIconKind::SearchText
                    }
                }
            };
            ToolStepDescriptorView {
                kind: ToolStepKind::Search,
                icon_kind: search_icon,
                verb: verb.to_string(),
                target: query.clone(),
                secondary_meta: scope_rel.map(|s| format!("in {s}")),
                open_path: None,
                additions,
                deletions,
                exit_code: None,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: false,
            }
        }
        ToolCallDetail::Shell {
            command,
            exit_code,
            output_preview,
            ..
        } => {
            let verb = if is_denied {
                "Stopped running the command"
            } else if is_failed {
                "Command failed"
            } else if is_running {
                "Running"
            } else {
                "Ran"
            };
            ToolStepDescriptorView {
                kind: ToolStepKind::Shell,
                icon_kind: ToolIconKind::Shell,
                verb: verb.to_string(),
                target: if command.is_empty() {
                    "command".to_string()
                } else {
                    command.clone()
                },
                secondary_meta: None,
                open_path: None,
                additions,
                deletions,
                exit_code: *exit_code,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: !command.is_empty()
                    || output_preview.as_ref().is_some_and(|o| !o.is_empty()),
            }
        }
        ToolCallDetail::Subagent {
            role,
            prompt_preview,
            ..
        } => {
            let verb = if is_denied {
                "Stopped subagent"
            } else if is_failed {
                "Subagent failed"
            } else if is_running {
                "Running subagent"
            } else {
                "Ran subagent"
            };
            ToolStepDescriptorView {
                kind: ToolStepKind::Subagent,
                icon_kind: ToolIconKind::Subagent,
                verb: verb.to_string(),
                target: if !role.is_empty() {
                    role.clone()
                } else {
                    prompt_preview.clone()
                },
                secondary_meta: None,
                open_path: None,
                additions,
                deletions,
                exit_code: None,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: !prompt_preview.is_empty(),
            }
        }
        ToolCallDetail::Generic {
            tool_name,
            arguments_json,
        } => {
            if let Some(wait_count) = parse_wait_agents_target_count(tool_name, arguments_json) {
                let verb = if is_denied {
                    "Cancelled subagent wait".to_string()
                } else if is_failed {
                    "Subagent wait failed".to_string()
                } else if is_running {
                    if wait_count <= 1 {
                        "Waiting for subagent".to_string()
                    } else {
                        format!("Waiting for {wait_count} subagents")
                    }
                } else if wait_count <= 1 {
                    "Waited for subagent".to_string()
                } else {
                    format!("Waited for {wait_count} subagents")
                };
                let clean_args = arguments_json.trim();
                let has_non_empty_args =
                    !clean_args.is_empty() && clean_args != "{}" && clean_args != "null";
                return ToolStepDescriptorView {
                    kind: ToolStepKind::Generic,
                    icon_kind: ToolIconKind::Subagent,
                    verb,
                    target: String::new(),
                    secondary_meta: None,
                    open_path: None,
                    additions,
                    deletions,
                    exit_code: None,
                    is_running,
                    is_failed,
                    is_denied,
                    has_expandable_detail: has_non_empty_args,
                };
            }
            let parsed = parse_generic_tool_name(tool_name);
            let raw_title = summary_title.trim();
            let is_plan = PlanTool::named(tool_name).is_some();
            let is_plan_approval = orbit_protocol::is_plan_approval_tool_name(tool_name);
            let target = if !is_plan
                && !is_plan_approval
                && !raw_title.is_empty()
                && !raw_title.eq_ignore_ascii_case(tool_name.trim())
                && !raw_title.eq_ignore_ascii_case(&parsed.display_label)
            {
                raw_title.to_string()
            } else {
                String::new()
            };
            let verb = if is_plan {
                plan_action_label(status).to_owned()
            } else if is_plan_approval {
                match status {
                    ToolCallStatus::Running => "Requested plan approval".to_string(),
                    ToolCallStatus::Completed => "Approved plan".to_string(),
                    ToolCallStatus::Denied => "Plan changes requested".to_string(),
                    ToolCallStatus::Failed => "Plan approval failed".to_string(),
                }
            } else if is_denied {
                format!("Declined {}", parsed.display_label)
            } else if is_failed {
                format!("{} failed", parsed.display_label)
            } else {
                parsed.display_label
            };
            let clean_args = arguments_json.trim();
            let has_non_empty_args =
                !clean_args.is_empty() && clean_args != "{}" && clean_args != "null";
            let lower_tool = tool_name.trim().to_ascii_lowercase();
            let lower_verb = verb.trim().to_ascii_lowercase();
            let icon_kind = if is_plan
                || is_plan_approval
                || lower_tool.contains("todo")
                || lower_tool.contains("plan")
                || lower_tool.contains("update_steps")
                || lower_verb.contains("plan")
                || lower_verb.contains("todo")
            {
                ToolIconKind::Plan
            } else if lower_tool.contains("timer") || lower_tool.contains("schedule") {
                ToolIconKind::Timer
            } else if lower_tool.contains("send_message")
                || lower_tool.contains("message_peer")
                || lower_tool.contains("send_agent_prompt")
            {
                ToolIconKind::Message
            } else if lower_tool.starts_with("mcp_") || lower_tool.contains("mcp") {
                ToolIconKind::Mcp
            } else if lower_tool.contains("web") || lower_tool.contains("fetch") {
                ToolIconKind::Web
            } else {
                ToolIconKind::Generic
            };
            ToolStepDescriptorView {
                kind: ToolStepKind::Generic,
                icon_kind,
                verb,
                target,
                secondary_meta: None,
                open_path: None,
                additions,
                deletions,
                exit_code: None,
                is_running,
                is_failed,
                is_denied,
                has_expandable_detail: has_non_empty_args || has_first_diff_lines,
            }
        }
    }
}

fn parse_wait_agents_target_count(tool_name: &str, arguments_json: &str) -> Option<usize> {
    let lower = tool_name.trim().to_ascii_lowercase();
    let is_wait_tool = lower == "wait_agents"
        || lower == "wait_subagents"
        || lower.ends_with("__wait_agents")
        || lower.ends_with("__wait_subagents")
        || lower.ends_with("_wait_agents")
        || lower.ends_with("_wait_subagents")
        || lower.ends_with("/wait_agents")
        || lower.ends_with("/wait_subagents");
    let is_orbit_agent = lower == "orbit_agent"
        || lower.ends_with("__orbit_agent")
        || lower.ends_with("_orbit_agent")
        || lower.ends_with("/orbit_agent");

    let parsed_args = serde_json::from_str::<serde_json::Value>(arguments_json).ok();
    if !is_wait_tool {
        if !is_orbit_agent {
            return None;
        }
        let is_wait_action = parsed_args
            .as_ref()
            .and_then(|v| v.get("action"))
            .and_then(serde_json::Value::as_str)
            .is_some_and(|a| matches!(a.trim().to_ascii_lowercase().as_str(), "wait" | "await"));
        if !is_wait_action {
            return None;
        }
    }

    let array_count = parsed_args
        .as_ref()
        .and_then(|v| v.get("agent_ids"))
        .and_then(serde_json::Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter(|item| item.as_str().is_some_and(|s| !s.trim().is_empty()))
                .count()
        })
        .unwrap_or(0);
    Some(array_count.max(1))
}

pub fn describe_tool_step(
    item: &TimelineItemView,
    cwd: Option<&str>,
) -> Option<ToolStepDescriptorView> {
    match item {
        TimelineItemView::ToolCall {
            status,
            summary_title,
            detail,
            diff_files,
            ..
        } => Some(describe_tool_detail(
            *status,
            summary_title,
            detail,
            diff_files,
            cwd,
        )),
        _ => None,
    }
}

pub fn summarize_work_items(
    items: &[TimelineItemView],
    thought_duration_ms: Option<i64>,
) -> WorkSummaryResultView {
    struct ToolRef<'a> {
        status: ToolCallStatus,
        summary_title: &'a str,
        detail: &'a ToolCallDetail,
    }

    let mut tool_calls: Vec<ToolRef<'_>> = Vec::new();
    let mut thought_count: u32 = 0;
    let mut narration_count: u32 = 0;
    let mut permission_count: u32 = 0;
    let mut question_count: u32 = 0;
    let mut additions: u32 = 0;
    let mut deletions: u32 = 0;

    for it in items {
        match it {
            TimelineItemView::AssistantThinking { .. } => {
                thought_count += 1;
            }
            TimelineItemView::AssistantMessage { text, .. } => {
                if !text.trim().is_empty() {
                    narration_count += 1;
                }
            }
            TimelineItemView::PermissionRequest { .. } => {
                permission_count += 1;
            }
            TimelineItemView::QuestionRequest { .. } => {
                question_count += 1;
            }
            TimelineItemView::ToolCall {
                status,
                summary_title,
                detail,
                diff_files,
                ..
            } => {
                tool_calls.push(ToolRef {
                    status: *status,
                    summary_title,
                    detail,
                });
                for df in diff_files {
                    additions += df.additions;
                    deletions += df.deletions;
                }
            }
            _ => {}
        }
    }

    let mut failed_count: u32 = 0;
    let mut denied_count: u32 = 0;
    let mut trailing_failure_streak: u32 = 0;
    for tc in &tool_calls {
        match tc.status {
            ToolCallStatus::Failed => {
                failed_count += 1;
                trailing_failure_streak += 1;
            }
            ToolCallStatus::Denied => {
                denied_count += 1;
                trailing_failure_streak += 1;
            }
            ToolCallStatus::Completed => {
                trailing_failure_streak = 0;
            }
            ToolCallStatus::Running => {}
        }
    }

    let total_tc = tool_calls.len() as u32;
    let all_failed = total_tc > 0 && failed_count + denied_count == total_tc;
    let unrecovered_failure_count = if all_failed {
        failed_count + denied_count
    } else {
        trailing_failure_streak
    };

    let mut edited_paths: Vec<String> = Vec::new();
    let mut edit_pathless: u32 = 0;
    let mut edit_calls: u32 = 0;

    let mut created_paths: Vec<String> = Vec::new();
    let mut create_pathless: u32 = 0;
    let mut create_calls: u32 = 0;

    let mut read_paths: Vec<String> = Vec::new();
    let mut read_pathless: u32 = 0;
    let mut read_calls: u32 = 0;

    let mut command_count: u32 = 0;
    let mut grep_count: u32 = 0;
    let mut glob_count: u32 = 0;
    let mut web_search_count: u32 = 0;
    let mut subagent_count: u32 = 0;
    let mut mcp_servers: Vec<String> = Vec::new();
    let mut mcp_call_count: u32 = 0;
    let mut plan_call_count = 0;
    let mut last_plan_status = None;
    let mut other_tool_count: u32 = 0;

    let mut first_seen: HashMap<&'static str, usize> = HashMap::new();
    let mut mark_seen = |key: &'static str| {
        let next_order = first_seen.len();
        first_seen.entry(key).or_insert(next_order);
    };

    for tc in &tool_calls {
        match tc.detail {
            ToolCallDetail::FileEdit { path, .. } => {
                if is_file_create_detail(tc.summary_title, tc.detail) {
                    mark_seen("create");
                    create_calls += 1;
                    if !path.is_empty() {
                        push_unique(&mut created_paths, path);
                    } else {
                        create_pathless += 1;
                    }
                } else {
                    mark_seen("edit");
                    edit_calls += 1;
                    if !path.is_empty() {
                        push_unique(&mut edited_paths, path);
                    } else {
                        edit_pathless += 1;
                    }
                }
            }
            ToolCallDetail::FileRead { path, .. } => {
                mark_seen("explore");
                read_calls += 1;
                if !path.is_empty() {
                    push_unique(&mut read_paths, path);
                } else {
                    read_pathless += 1;
                }
            }
            ToolCallDetail::Search { query, .. } => {
                match classify_search_tool(query, tc.summary_title) {
                    SearchSubkind::Web => {
                        mark_seen("search_web");
                        web_search_count += 1;
                    }
                    SearchSubkind::Glob => {
                        mark_seen("explore");
                        glob_count += 1;
                    }
                    SearchSubkind::Grep => {
                        mark_seen("explore");
                        grep_count += 1;
                    }
                }
            }
            ToolCallDetail::Shell { .. } => {
                mark_seen("shell");
                command_count += 1;
            }
            ToolCallDetail::Subagent { .. } => {
                mark_seen("subagent");
                subagent_count += 1;
            }
            ToolCallDetail::Generic { tool_name, .. } => {
                if PlanTool::named(tool_name).is_some() {
                    mark_seen("plan");
                    plan_call_count += 1;
                    last_plan_status = Some(tc.status);
                    continue;
                }
                let parsed = parse_generic_tool_name(tool_name);
                if let Some(server) = parsed.server_name {
                    mark_seen("mcp");
                    mcp_call_count += 1;
                    push_unique(&mut mcp_servers, &server);
                } else {
                    mark_seen("other");
                    other_tool_count += 1;
                }
            }
        }
    }

    let edited_file_count = edited_paths.len() as u32 + edit_pathless;
    let created_file_count = created_paths.len() as u32 + create_pathless;
    let read_file_count = read_paths.len() as u32 + read_pathless;
    let search_count = grep_count + glob_count + web_search_count;
    let mcp_server_count = mcp_servers.len() as u32;
    let action_steps = total_tc;
    let total_steps = action_steps + thought_count + permission_count + question_count;

    let active_tail = items
        .iter()
        .rev()
        .find(|it| {
            matches!(
                it,
                TimelineItemView::ToolCall {
                    status: ToolCallStatus::Running,
                    ..
                }
            )
        })
        .or_else(|| items.last());
    let (live_label, live_detail) = build_live_step_status(active_tail);

    let mut label_includes_failure = false;
    let label = if tool_calls.is_empty() {
        if thought_count > 0 {
            format_thought_summary_label(thought_duration_ms, thought_count)
        } else if question_count > 0 {
            if question_count == 1 {
                "Asked a question".to_string()
            } else {
                format!("Asked {question_count} questions")
            }
        } else if permission_count > 0 {
            "Checked permissions".to_string()
        } else if narration_count > 0 {
            if narration_count == 1 {
                "1 note".to_string()
            } else {
                format!("{narration_count} notes")
            }
        } else {
            "Completed steps".to_string()
        }
    } else if tool_calls.len() == 1 {
        let single = &tool_calls[0];
        let (single_label, inc_fail) =
            summarize_single_tool_call(single.status, single.summary_title, single.detail);
        label_includes_failure = inc_fail;
        single_label
    } else if denied_count == total_tc {
        label_includes_failure = true;
        "You declined".to_string()
    } else {
        struct Bucket {
            label: String,
            tier: u8,
            raw_call_count: u32,
            first_order: usize,
        }

        let is_sole_category = first_seen.len() == 1;
        let mut buckets: Vec<Bucket> = Vec::new();

        if edited_file_count > 0 {
            let sole_name = if is_sole_category && edited_paths.len() == 1 {
                basename_of_path(&edited_paths[0])
            } else {
                String::new()
            };
            let lbl = if !sole_name.is_empty() {
                format!("Edited {sole_name}")
            } else if edited_file_count == 1 {
                "Edited a file".to_string()
            } else {
                "Edited files".to_string()
            };
            buckets.push(Bucket {
                label: lbl,
                tier: 1,
                raw_call_count: edit_calls,
                first_order: first_seen.get("edit").copied().unwrap_or(0),
            });
        }

        if created_file_count > 0 {
            let sole_name = if is_sole_category && created_paths.len() == 1 {
                basename_of_path(&created_paths[0])
            } else {
                String::new()
            };
            let lbl = if !sole_name.is_empty() {
                format!("Created {sole_name}")
            } else if created_file_count == 1 {
                "Created a file".to_string()
            } else {
                "Created files".to_string()
            };
            buckets.push(Bucket {
                label: lbl,
                tier: 1,
                raw_call_count: create_calls,
                first_order: first_seen.get("create").copied().unwrap_or(0),
            });
        }

        if subagent_count > 0 {
            buckets.push(Bucket {
                label: if subagent_count == 1 {
                    "Ran an agent".to_string()
                } else {
                    "Ran agents".to_string()
                },
                tier: 2,
                raw_call_count: subagent_count,
                first_order: first_seen.get("subagent").copied().unwrap_or(0),
            });
        }

        if mcp_server_count > 0 {
            let first_server = mcp_servers
                .first()
                .map(String::as_str)
                .unwrap_or("connector");
            buckets.push(Bucket {
                label: if mcp_server_count == 1 {
                    format!("Used {first_server} integration")
                } else {
                    "Used integrations".to_string()
                },
                tier: 2,
                raw_call_count: mcp_call_count,
                first_order: first_seen.get("mcp").copied().unwrap_or(0),
            });
        }

        if read_file_count > 0 || grep_count > 0 || glob_count > 0 {
            let explore_calls = read_calls + grep_count + glob_count;
            let lbl = if read_file_count > 0 {
                let sole_name = if is_sole_category
                    && read_paths.len() == 1
                    && grep_count == 0
                    && glob_count == 0
                {
                    basename_of_path(&read_paths[0])
                } else {
                    String::new()
                };
                if !sole_name.is_empty() {
                    format!("Read {sole_name}")
                } else if read_file_count == 1 && grep_count == 0 && glob_count == 0 {
                    "Read a file".to_string()
                } else {
                    "Read files".to_string()
                }
            } else if grep_count > 0 {
                "Searched files".to_string()
            } else {
                "Looked for files".to_string()
            };
            buckets.push(Bucket {
                label: lbl,
                tier: 3,
                raw_call_count: explore_calls,
                first_order: first_seen.get("explore").copied().unwrap_or(0),
            });
        }

        if web_search_count > 0 {
            buckets.push(Bucket {
                label: "Searched the web".to_string(),
                tier: 3,
                raw_call_count: web_search_count,
                first_order: first_seen.get("search_web").copied().unwrap_or(0),
            });
        }

        if command_count > 0 {
            buckets.push(Bucket {
                label: if command_count == 1 {
                    "Ran a command".to_string()
                } else {
                    "Ran commands".to_string()
                },
                tier: 4,
                raw_call_count: command_count,
                first_order: first_seen.get("shell").copied().unwrap_or(0),
            });
        }

        if other_tool_count > 0 {
            buckets.push(Bucket {
                label: if other_tool_count == 1 {
                    "Used a tool".to_string()
                } else {
                    "Used tools".to_string()
                },
                tier: 4,
                raw_call_count: other_tool_count,
                first_order: first_seen.get("other").copied().unwrap_or(0),
            });
        }

        if let Some(status) = last_plan_status {
            buckets.push(Bucket {
                label: plan_action_label(status).to_owned(),
                tier: 5,
                raw_call_count: plan_call_count,
                first_order: first_seen.get("plan").copied().unwrap_or(0),
            });
        }

        buckets.sort_by(|a, b| {
            a.tier
                .cmp(&b.tier)
                .then_with(|| b.raw_call_count.cmp(&a.raw_call_count))
                .then_with(|| a.first_order.cmp(&b.first_order))
        });

        let formatted = buckets
            .iter()
            .enumerate()
            .map(|(idx, b)| {
                if idx == 0 {
                    b.label.clone()
                } else {
                    lowercase_clause_lead(&b.label)
                }
            })
            .collect::<Vec<_>>()
            .join(", ");

        if !formatted.is_empty() {
            formatted
        } else {
            "Used tools".to_string()
        }
    };

    WorkSummaryResultView {
        counts: TurnWorkCountsView {
            edited_file_count,
            created_file_count,
            command_count,
            read_file_count,
            search_count,
            subagent_count,
            mcp_server_count,
            other_tool_count,
            thought_count,
            narration_count,
            action_steps,
            total_steps,
            failed_count,
            denied_count,
            unrecovered_failure_count,
            additions,
            deletions,
        },
        label,
        live_label,
        live_detail,
        label_includes_failure,
    }
}

#[derive(Debug, Clone)]
pub struct SlicedStageTurns {
    pub turns: Vec<StageTurnView>,
    pub turn_item_starts: Vec<usize>,
}

fn starts_stage_turn_with_options(
    item: &TimelineItemView,
    has_open_turn: bool,
    current_turn_has_settled_assistant: bool,
    split_finish_reports: bool,
) -> bool {
    match item {
        TimelineItemView::UserPrompt { .. } => true,
        TimelineItemView::AgentMessage {
            kind,
            delivery_status,
            blocking_turn_id,
            permission_context,
            ..
        } => {
            if split_finish_reports
                && matches!(kind, AgentMessageKind::FinishNotification)
                && permission_context.is_none()
                && (!has_open_turn
                    || (current_turn_has_settled_assistant
                        && (blocking_turn_id.is_none()
                            || !matches!(
                                delivery_status,
                                Some(orbit_protocol::AgentMessageDeliveryStatus::Queued)
                            ))))
            {
                return true;
            }
            let stay_inline = has_open_turn
                && (matches!(
                    kind,
                    AgentMessageKind::FinishNotification | AgentMessageKind::Heartbeat
                ) || (matches!(
                    delivery_status,
                    Some(orbit_protocol::AgentMessageDeliveryStatus::Queued)
                ) && (blocking_turn_id.is_some()
                    || !current_turn_has_settled_assistant))
                    || (delivery_status.is_some() && !current_turn_has_settled_assistant));
            !stay_inline
        }
        _ => false,
    }
}

fn starts_stage_turn(
    item: &TimelineItemView,
    has_open_turn: bool,
    current_turn_has_settled_assistant: bool,
) -> bool {
    starts_stage_turn_with_options(
        item,
        has_open_turn,
        current_turn_has_settled_assistant,
        false,
    )
}

/// Builds semantic turns starting at `start_item_idx` (and `start_turn_index`),
/// allowing `OrbitAppCore` to recompute only the active tail when streaming deltas arrive.
pub fn process_timeline_turns_slice(
    items: &[TimelineItemView],
    start_item_idx: usize,
    start_turn_index: u32,
    cwd: Option<&str>,
) -> SlicedStageTurns {
    process_timeline_turns_slice_with_options(items, start_item_idx, start_turn_index, cwd, false)
}

/// Builds semantic turns with optional `split_finish_reports` (enabled for Personal Agent threads
/// so background worker completion reports open their own clean assistant report turn instead of
/// gluing onto an unrelated earlier user turn), while preserving authoritative `turn_id` routing
/// across delayed recovery (`R8-02`).
pub fn process_timeline_turns_slice_with_options(
    items: &[TimelineItemView],
    start_item_idx: usize,
    start_turn_index: u32,
    cwd: Option<&str>,
    split_finish_reports: bool,
) -> SlicedStageTurns {
    process_timeline_turns_slice_borrowed(
        items,
        start_item_idx,
        start_turn_index,
        cwd,
        split_finish_reports,
    )
}

pub(crate) fn process_timeline_turns_slice_borrowed<T: std::borrow::Borrow<TimelineItemView>>(
    items: &[T],
    start_item_idx: usize,
    start_turn_index: u32,
    cwd: Option<&str>,
    split_finish_reports: bool,
) -> SlicedStageTurns {
    struct TurnBuilder {
        prompt: Option<TimelineItemView>,
        body: Vec<TimelineItemView>,
        item_start: usize,
    }

    let mut builders: Vec<TurnBuilder> = Vec::new();
    let mut turn_idx_by_id: std::collections::HashMap<String, usize> =
        std::collections::HashMap::new();
    // Finish notifications that arrived mid-turn while the open turn had not yet produced its
    // settled assistant reply are deferred until the open turn's reply settles, preventing
    // them from splitting the active turn prematurely and stealing its assistant message.
    let mut deferred_finish_reports: Vec<(usize, TimelineItemView)> = Vec::new();

    for (abs_idx, raw_item_entry) in items.iter().enumerate().skip(start_item_idx) {
        let raw_item = raw_item_entry.borrow();
        let item = enrich_item_descriptor(raw_item, cwd);
        if let TimelineItemView::PermissionRequest {
            ref resolved_decision,
            ..
        } = item
            && resolved_decision.is_none()
        {
            continue;
        }
        if let TimelineItemView::QuestionRequest {
            ref resolved_answers,
            ..
        } = item
            && resolved_answers.is_none()
        {
            continue;
        }

        let current_turn_has_settled_assistant = builders.last().is_some_and(|b| {
            b.body.iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::AssistantMessage {
                        streaming: false,
                        ..
                    }
                )
            })
        });

        // Once the open turn has settled its assistant reply, promote any deferred mid-turn
        // finish notifications into their own independent report turn BEFORE the next turn's
        // content (or user prompt) begins. Share `group_start` across the interleaved pair so
        // incremental tail rebuilds never slice between Turn 0 and Turn 1 and duplicate Turn 0's reply.
        if split_finish_reports
            && !deferred_finish_reports.is_empty()
            && current_turn_has_settled_assistant
        {
            let group_start = builders
                .last()
                .map(|b| b.item_start)
                .unwrap_or(start_item_idx);
            let mut drained = deferred_finish_reports.drain(..);
            if let Some((_, first_item)) = drained.next() {
                let b_idx = builders.len();
                if let Some(tid) = first_item.turn_id() {
                    turn_idx_by_id.insert(tid.to_string(), b_idx);
                }
                builders.push(TurnBuilder {
                    prompt: Some(first_item),
                    body: drained.map(|(_, it)| it).collect(),
                    item_start: group_start,
                });
            }
        }

        let has_open_turn = !builders.is_empty();
        let current_turn_has_settled_assistant = builders.last().is_some_and(|b| {
            b.body.iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::AssistantMessage {
                        streaming: false,
                        ..
                    }
                )
            })
        });

        // Defer mid-turn dispatched/settled FinishNotifications on Personal Agent threads until
        // the open non-report turn settles its own assistant reply so Turn 1 never loses its reply.
        let current_prompt_is_finish = builders.last().is_some_and(|b| {
            matches!(
                b.prompt,
                Some(TimelineItemView::AgentMessage {
                    kind: AgentMessageKind::FinishNotification,
                    ..
                })
            )
        });
        if split_finish_reports
            && has_open_turn
            && !current_turn_has_settled_assistant
            && !current_prompt_is_finish
            && let TimelineItemView::AgentMessage {
                kind: AgentMessageKind::FinishNotification,
                permission_context: None,
                delivery_status,
                ..
            } = &item
            && !matches!(
                delivery_status,
                Some(orbit_protocol::AgentMessageDeliveryStatus::Queued)
            )
        {
            deferred_finish_reports.push((abs_idx, item));
            continue;
        }

        if starts_stage_turn_with_options(
            &item,
            has_open_turn,
            current_turn_has_settled_assistant,
            split_finish_reports,
        ) {
            let b_idx = builders.len();
            if let Some(tid) = item.turn_id() {
                turn_idx_by_id.insert(tid.to_string(), b_idx);
            }
            builders.push(TurnBuilder {
                prompt: Some(item),
                body: Vec::new(),
                item_start: abs_idx,
            });
            continue;
        }

        // Route non-prompt turn items by authoritative `turn_id` whenever an earlier turn with
        // that `turn_id` already exists (e.g. a live reply for Turn B arriving after delayed
        // recovery committed Turn A at a higher seq — R8-02). Fall back to the latest open turn
        // when `turn_id` is absent or unmatched.
        if let Some(tid) = item.turn_id()
            && let Some(&target_idx) = turn_idx_by_id.get(tid)
        {
            builders[target_idx].body.push(item);
            continue;
        }

        if builders.is_empty() {
            if let Some(tid) = item.turn_id() {
                turn_idx_by_id.insert(tid.to_string(), 0);
            }
            builders.push(TurnBuilder {
                prompt: None,
                body: Vec::new(),
                item_start: abs_idx,
            });
        }
        if let Some(last) = builders.last_mut() {
            last.body.push(item);
        }
    }

    let final_turn_has_settled_assistant = builders.last().is_some_and(|b| {
        b.body.iter().any(|it| {
            matches!(
                it,
                TimelineItemView::AssistantMessage {
                    streaming: false,
                    ..
                }
            )
        })
    });
    if split_finish_reports && !deferred_finish_reports.is_empty() {
        if final_turn_has_settled_assistant {
            let group_start = builders
                .last()
                .map(|b| b.item_start)
                .unwrap_or(start_item_idx);
            let mut drained = deferred_finish_reports.drain(..);
            if let Some((_, first_item)) = drained.next() {
                builders.push(TurnBuilder {
                    prompt: Some(first_item),
                    body: drained.map(|(_, it)| it).collect(),
                    item_start: group_start,
                });
            }
        } else {
            if builders.is_empty() {
                let first_start = deferred_finish_reports
                    .first()
                    .map(|(idx, _)| *idx)
                    .unwrap_or(start_item_idx);
                builders.push(TurnBuilder {
                    prompt: None,
                    body: Vec::new(),
                    item_start: first_start,
                });
            }
            if let Some(last) = builders.last_mut() {
                last.body
                    .extend(deferred_finish_reports.drain(..).map(|(_, it)| it));
            }
        }
    }

    let mut turns: Vec<StageTurnView> = Vec::with_capacity(builders.len());
    let mut turn_item_starts: Vec<usize> = Vec::with_capacity(builders.len());
    for (offset, b) in builders.into_iter().enumerate() {
        let idx = start_turn_index + offset as u32;
        turns.push(finalize_turn(idx, b.prompt, b.body, cwd));
        turn_item_starts.push(b.item_start);
    }

    SlicedStageTurns {
        turns,
        turn_item_starts,
    }
}

/// Collects unresolved HITL gates, structured pending plan approval, deduplicated session-wide
/// tool diffs, and derived session insights in a single pass.
pub fn collect_stage_auxiliary_state(
    items: &[TimelineItemView],
    cwd: Option<&str>,
    current_agent: Option<&AgentCardView>,
    host_agents: &[AgentCardView],
    provider_subagents: &[ProviderSubagentDescriptor],
) -> (
    Vec<TimelineItemView>,
    Vec<TimelineItemView>,
    Option<PendingPlanApprovalView>,
    Vec<DiffFileView>,
    SessionInsightsView,
) {
    collect_stage_auxiliary_state_borrowed(
        items,
        cwd,
        current_agent,
        host_agents,
        provider_subagents,
    )
}

pub(crate) fn collect_stage_auxiliary_state_borrowed<T: std::borrow::Borrow<TimelineItemView>>(
    items: &[T],
    cwd: Option<&str>,
    current_agent: Option<&AgentCardView>,
    host_agents: &[AgentCardView],
    provider_subagents: &[ProviderSubagentDescriptor],
) -> (
    Vec<TimelineItemView>,
    Vec<TimelineItemView>,
    Option<PendingPlanApprovalView>,
    Vec<DiffFileView>,
    SessionInsightsView,
) {
    const MAX_SESSION_TURN_DIFF_FILES: usize = 64;

    let mut pending_permissions: Vec<TimelineItemView> = Vec::new();
    let mut pending_questions: Vec<TimelineItemView> = Vec::new();
    let mut pending_plan_approval: Option<PendingPlanApprovalView> = None;
    let mut diff_index_by_path: std::collections::HashMap<String, usize> =
        std::collections::HashMap::new();
    let mut session_turn_diffs: Vec<DiffFileView> = Vec::new();

    let suppress_stale_gates = current_agent.is_some_and(|ag| {
        ag.archived_at_rfc3339.is_some()
            || matches!(
                ag.status,
                orbit_protocol::AgentStatus::Closed | orbit_protocol::AgentStatus::Error { .. }
            )
    });

    for raw_item_entry in items {
        let raw_item = raw_item_entry.borrow();
        match raw_item {
            TimelineItemView::ToolCall { diff_files, .. } => {
                for df in diff_files {
                    if let Some(&idx) = diff_index_by_path.get(&df.path) {
                        session_turn_diffs[idx] = df.clone();
                    } else if session_turn_diffs.len() < MAX_SESSION_TURN_DIFF_FILES {
                        diff_index_by_path.insert(df.path.clone(), session_turn_diffs.len());
                        session_turn_diffs.push(df.clone());
                    }
                }
            }
            TimelineItemView::PermissionRequest {
                seq,
                request_id,
                title,
                resolved_decision,
                plan_approval,
                timestamp_ms,
                ..
            } if resolved_decision.is_none() && !suppress_stale_gates => {
                if let Some(plan) = plan_approval {
                    let blocks = parse_markdown_blocks(&plan.plan_markdown, false);
                    pending_plan_approval = Some(PendingPlanApprovalView {
                        seq: *seq,
                        request_id: request_id.clone(),
                        title: title.clone(),
                        plan_markdown: plan.plan_markdown.clone(),
                        plan_title: plan.plan_title.clone(),
                        plan_file_path: plan.plan_file_path.clone(),
                        summary: plan.summary.clone(),
                        allowed_prompts: plan.allowed_prompts.clone(),
                        source: plan.source.clone(),
                        blocks,
                        timestamp_ms: *timestamp_ms,
                    });
                }
                pending_permissions.push(raw_item.clone());
            }
            TimelineItemView::QuestionRequest {
                resolved_answers, ..
            } if resolved_answers.is_none() && !suppress_stale_gates => {
                pending_questions.push(raw_item.clone());
            }
            _ => {}
        }
    }

    let insights = derive_session_insights_borrowed(
        items,
        cwd,
        current_agent,
        host_agents,
        provider_subagents,
    );
    (
        pending_permissions,
        pending_questions,
        pending_plan_approval,
        session_turn_diffs,
        insights,
    )
}

/// Settles any leftover running tool calls, streaming assistant messages, or unresolved
/// permission/question gates in a timeline slice belonging to an already-finished session/subagent
/// so turn projection never keeps phantom `has_active_item = true`, shimmering `Running…` step
/// summaries, or dead approval cards.
pub fn settle_timeline_items_for_finished_session(
    items: &mut [TimelineItemView],
    terminal_status: ToolCallStatus,
) {
    for item in items.iter_mut() {
        match item {
            TimelineItemView::ToolCall {
                status,
                step_descriptor,
                ..
            } if *status == ToolCallStatus::Running => {
                *status = terminal_status;
                *step_descriptor = None;
            }
            TimelineItemView::AssistantMessage { streaming, .. } if *streaming => {
                *streaming = false;
            }
            TimelineItemView::PermissionRequest {
                resolved_decision, ..
            } if resolved_decision.is_none() => {
                *resolved_decision = Some("cancelled".to_string());
            }
            TimelineItemView::QuestionRequest {
                resolved_answers, ..
            } if resolved_answers.is_none() => {
                *resolved_answers = Some(Vec::new());
            }
            _ => {}
        }
    }
}

pub fn process_timeline_for_stage(
    items: &[TimelineItemView],
    cwd: Option<&str>,
) -> (
    Vec<StageTurnView>,
    Vec<TimelineItemView>,
    Vec<TimelineItemView>,
    Vec<DiffFileView>,
) {
    let sliced = process_timeline_turns_slice(items, 0, 0, cwd);
    let (pending_permissions, pending_questions, _, session_turn_diffs, _) =
        collect_stage_auxiliary_state(items, cwd, None, &[], &[]);
    (
        sliced.turns,
        pending_permissions,
        pending_questions,
        session_turn_diffs,
    )
}

fn enrich_item_descriptor(item: &TimelineItemView, cwd: Option<&str>) -> TimelineItemView {
    let mut cloned = item.clone();
    if let TimelineItemView::ToolCall {
        status,
        ref summary_title,
        ref detail,
        ref diff_files,
        ref mut step_descriptor,
        ..
    } = cloned
        && step_descriptor.is_none()
    {
        *step_descriptor = Some(describe_tool_detail(
            status,
            summary_title,
            detail,
            diff_files,
            cwd,
        ));
    }
    cloned
}

fn finalize_turn(
    turn_index: u32,
    opener: Option<TimelineItemView>,
    body_items: Vec<TimelineItemView>,
    cwd: Option<&str>,
) -> StageTurnView {
    let (user_prompt, agent_message) = match opener {
        Some(item @ TimelineItemView::AgentMessage { .. }) => (None, Some(item)),
        other => (other, None),
    };
    let anchor_opener = user_prompt.as_ref().or(agent_message.as_ref());

    let anchor_seq = anchor_opener
        .map(timeline_item_seq)
        .or_else(|| body_items.first().map(timeline_item_seq))
        .unwrap_or(u64::from(turn_index));

    let key = match (&user_prompt, &agent_message) {
        (Some(TimelineItemView::UserPrompt { message_id, .. }), _) => format!("turn-{message_id}"),
        (_, Some(TimelineItemView::AgentMessage { message_id, .. })) => {
            format!("turn-am-{message_id}")
        }
        _ => body_items
            .first()
            .map(|it| format!("turn-init-{}", stable_timeline_item_key(it)))
            .unwrap_or_else(|| format!("turn-init-idx-{turn_index}")),
    };

    let raw_body_max_seq = body_items.iter().map(timeline_item_seq).max().unwrap_or(0);
    let body_items = coalesce_turn_retry_notices(&body_items);

    let is_compaction_command = match &user_prompt {
        Some(TimelineItemView::UserPrompt { text, badges, .. }) => {
            orbit_protocol::is_compaction_command(text, badges)
        }
        _ => false,
    };

    let mut notices: Vec<TimelineItemView> = Vec::new();
    let mut compactions: Vec<TurnCompactionItemView> = Vec::new();
    let mut non_notice_body: Vec<TimelineItemView> = Vec::new();
    let mut has_error = false;
    let mut has_active_item = false;

    let mut diff_paths_order: Vec<String> = Vec::new();
    let mut diff_by_path: HashMap<String, TurnFileDiffSummaryView> = HashMap::new();

    for it in &body_items {
        match it {
            TimelineItemView::ToolCall {
                status,
                detail,
                diff_files,
                ..
            } => {
                if *status == ToolCallStatus::Running {
                    has_active_item = true;
                }
                if matches!(status, ToolCallStatus::Failed | ToolCallStatus::Denied) {
                    has_error = true;
                }
                for df in diff_files {
                    if matches!(status, ToolCallStatus::Failed | ToolCallStatus::Denied)
                        || orbit_protocol::looks_like_plan_file_path(&df.path)
                    {
                        continue;
                    }
                    let norm_path = strip_workspace_prefix(&df.path, cwd);
                    let key_path = if norm_path.is_empty() {
                        df.path.clone()
                    } else {
                        norm_path
                    };
                    if let Some(existing) = diff_by_path.get_mut(&key_path) {
                        existing.additions += df.additions;
                        existing.deletions += df.deletions;
                    } else {
                        diff_paths_order.push(key_path.clone());
                        diff_by_path.insert(
                            key_path.clone(),
                            TurnFileDiffSummaryView {
                                path: key_path,
                                additions: df.additions,
                                deletions: df.deletions,
                            },
                        );
                    }
                }
                if !matches!(status, ToolCallStatus::Failed | ToolCallStatus::Denied)
                    && let ToolCallDetail::FileEdit { path, .. } = detail
                    && !path.is_empty()
                    && !orbit_protocol::looks_like_plan_file_path(path)
                {
                    let norm_path = strip_workspace_prefix(path, cwd);
                    let key_path = if norm_path.is_empty() {
                        path.clone()
                    } else {
                        norm_path
                    };
                    if !diff_by_path.contains_key(&key_path) {
                        diff_paths_order.push(key_path.clone());
                        diff_by_path.insert(
                            key_path.clone(),
                            TurnFileDiffSummaryView {
                                path: key_path,
                                additions: 0,
                                deletions: 0,
                            },
                        );
                    }
                }
            }
            TimelineItemView::AssistantMessage {
                streaming: true, ..
            } => {
                has_active_item = true;
            }
            _ => {}
        }

        if let TimelineItemView::Notice {
            seq,
            ref level,
            ref message,
            ..
        } = *it
        {
            if is_compaction_notice(level, message) {
                if !is_live_compaction_notice(level, message) {
                    let normalized = normalize_compaction_label(message, is_compaction_command);
                    let is_dup = compactions
                        .last()
                        .is_some_and(|prev| prev.label == normalized);
                    if !is_dup {
                        compactions.push(TurnCompactionItemView {
                            seq,
                            label: normalized,
                        });
                    }
                }
            } else {
                notices.push(it.clone());
            }
            continue;
        }

        if matches!(it, TimelineItemView::AgentMessage { .. }) {
            continue;
        }

        non_notice_body.push(it.clone());
    }

    let mut terminal_reply_index: Option<usize> = None;
    for (idx, candidate) in non_notice_body.iter().enumerate().rev() {
        match candidate {
            TimelineItemView::AssistantMessage {
                text, streaming, ..
            } => {
                if text.trim().is_empty() && !*streaming {
                    continue;
                }
                terminal_reply_index = Some(idx);
                break;
            }
            _ if is_step_row_item(candidate) => {
                break;
            }
            _ => {}
        }
    }

    let candidate_folded: &[TimelineItemView] = match terminal_reply_index {
        Some(idx) if idx > 0 => &non_notice_body[..idx],
        None => &non_notice_body,
        _ => &[],
    };

    let folded_has_running_tool = candidate_folded.iter().any(|it| {
        matches!(
            it,
            TimelineItemView::ToolCall {
                status: ToolCallStatus::Running,
                ..
            }
        )
    });

    let terminal_reply = match terminal_reply_index {
        Some(idx) if !folded_has_running_tool => Some(non_notice_body[idx].clone()),
        _ => None,
    };

    let folded_steps: Vec<TimelineItemView> =
        if let (Some(_), Some(idx)) = (&terminal_reply, terminal_reply_index) {
            non_notice_body[..idx].to_vec()
        } else if terminal_reply_index.is_none() {
            non_notice_body.clone()
        } else {
            Vec::new()
        };

    let thought_duration_ms = compute_thought_duration_ms(&folded_steps, terminal_reply.as_ref());
    let summary = summarize_work_items(&folded_steps, thought_duration_ms);
    let full_turn_tool_summary = summarize_work_items(&non_notice_body, thought_duration_ms);

    let started_at_ms = anchor_opener
        .and_then(timeline_item_timestamp_ms)
        .or_else(|| body_items.iter().find_map(timeline_item_timestamp_ms));

    let work_start_ms = folded_steps
        .iter()
        .find_map(timeline_item_timestamp_ms)
        .or_else(|| anchor_opener.and_then(timeline_item_timestamp_ms));
    let work_end_ms = terminal_reply
        .as_ref()
        .and_then(timeline_item_timestamp_ms)
        .or_else(|| {
            folded_steps
                .iter()
                .rev()
                .find_map(timeline_item_timestamp_ms)
        });
    let work_duration_ms = match (work_start_ms, work_end_ms) {
        (Some(start), Some(end)) if end - start >= 1000 => Some(end - start),
        _ => None,
    };

    let completed_at_ms = terminal_reply
        .as_ref()
        .and_then(timeline_item_timestamp_ms)
        .or_else(|| body_items.iter().rev().find_map(timeline_item_timestamp_ms))
        .or(started_at_ms);

    let turn_duration_ms = match (started_at_ms, completed_at_ms) {
        (Some(start), Some(end)) if end > start => Some(end - start),
        _ => None,
    };

    let mut latest_activity_ms = started_at_ms;
    let mut latest_visible_progress_ms = anchor_opener
        .and_then(timeline_item_timestamp_ms)
        .or(started_at_ms);
    if let Some(ts) = anchor_opener.and_then(timeline_item_timestamp_ms) {
        latest_activity_ms = Some(latest_activity_ms.map_or(ts, |prev| prev.max(ts)));
    }
    for it in &body_items {
        if let Some(ts) = timeline_item_timestamp_ms(it) {
            latest_activity_ms = Some(latest_activity_ms.map_or(ts, |prev| prev.max(ts)));
            if matches!(
                it,
                TimelineItemView::ToolCall { .. } | TimelineItemView::AssistantMessage { .. }
            ) {
                latest_visible_progress_ms =
                    Some(latest_visible_progress_ms.map_or(ts, |prev| prev.max(ts)));
            }
        }
    }

    let last_assistant_reply = non_notice_body
        .iter()
        .rev()
        .find(|it| matches!(it, TimelineItemView::AssistantMessage { text, .. } if !text.trim().is_empty()))
        .map(|it| match it {
            TimelineItemView::AssistantMessage {
                seq,
                item_id,
                text,
                streaming,
                timestamp_ms,
                ..
            } => TimelineItemView::AssistantMessage {
                seq: *seq,
                turn_id: None,
                item_id: item_id.clone(),
                text: text.clone(),
                streaming: *streaming,
                blocks: Vec::new(),
                timestamp_ms: *timestamp_ms,
            },
            other => other.clone(),
        });

    let turn_diffs: Vec<TurnFileDiffSummaryView> = diff_paths_order
        .into_iter()
        .filter_map(|p| diff_by_path.remove(&p))
        .collect();

    let live_segments = build_live_segments(&body_items, started_at_ms, is_compaction_command);
    let display_segments = build_coalesced_display_segments(&live_segments);
    let effective_segments = display_segments.as_deref().unwrap_or(&live_segments);
    let fold_hint = Some(compute_turn_fold_hint(effective_segments, has_active_item));

    let is_compaction_marker = is_compaction_command
        && folded_steps.is_empty()
        && terminal_reply.is_none()
        && last_assistant_reply.is_none();
    let has_visible_body = if is_compaction_marker {
        false
    } else if !live_segments.is_empty() {
        live_segments.iter().any(segment_contributes_visible_body)
    } else {
        !folded_steps.is_empty()
            || terminal_reply.is_some()
            || last_assistant_reply.is_some()
            || !notices.is_empty()
    };

    let mut max_seq = anchor_seq;
    let mut record_seq = |seq: u64| {
        if seq > max_seq {
            max_seq = seq;
        }
    };
    if let Some(item) = &user_prompt {
        record_seq(timeline_item_seq(item));
    }
    if let Some(item) = &agent_message {
        record_seq(timeline_item_seq(item));
    }
    if let Some(item) = &terminal_reply {
        record_seq(timeline_item_seq(item));
    }
    if let Some(item) = &last_assistant_reply {
        record_seq(timeline_item_seq(item));
    }
    for item in &folded_steps {
        record_seq(timeline_item_seq(item));
    }
    for item in &notices {
        record_seq(timeline_item_seq(item));
    }
    for comp in &compactions {
        record_seq(comp.seq);
    }
    for seg in &live_segments {
        record_segment_max_seq(seg, &mut record_seq);
    }
    if let Some(segs) = &display_segments {
        for seg in segs {
            record_segment_max_seq(seg, &mut record_seq);
        }
    }
    record_seq(raw_body_max_seq);
    let fork_up_to_seq = (max_seq > 0).then_some(max_seq);

    let footer_reply_text = extract_non_empty_assistant_text(last_assistant_reply.as_ref())
        .or_else(|| extract_non_empty_assistant_text(terminal_reply.as_ref()))
        .or_else(|| {
            effective_segments.iter().rev().find_map(|seg| match seg {
                TurnLiveSegmentView::AssistantMessage { item, .. } => {
                    extract_non_empty_assistant_text(Some(item))
                }
                _ => None,
            })
        });

    let effective_work_duration_ms = {
        let base = if work_duration_ms.is_some_and(|ms| ms >= 1000) {
            work_duration_ms
        } else if turn_duration_ms.is_some_and(|ms| ms >= 1000) {
            turn_duration_ms
        } else if let (Some(start), Some(end)) = (started_at_ms, completed_at_ms)
            && end > start
            && end - start >= 1000
        {
            Some(end - start)
        } else {
            None
        };
        base.or_else(|| {
            let seg_sum: i64 = effective_segments
                .iter()
                .filter_map(|seg| match seg {
                    TurnLiveSegmentView::StepGroup {
                        work_duration_ms: Some(ms),
                        ..
                    } if *ms > 0 => Some(*ms),
                    _ => None,
                })
                .sum();
            (seg_sum >= 1000).then_some(seg_sum)
        })
    };

    let has_prior_settled_boundary = live_segments.iter().any(|seg| match seg {
        TurnLiveSegmentView::AssistantMessage { item, .. } => matches!(
            item,
            TimelineItemView::AssistantMessage {
                streaming: false,
                ..
            }
        ),
        TurnLiveSegmentView::Wakeup { .. } | TurnLiveSegmentView::Compaction { .. } => true,
        _ => false,
    });
    let trailing_activity_started_at_ms = if anchor_opener.is_some() && !has_prior_settled_boundary
    {
        started_at_ms
    } else {
        latest_activity_ms
    };

    StageTurnView {
        key,
        turn_index,
        anchor_seq,
        user_prompt,
        agent_message,
        is_compaction_command,
        folded_steps,
        work_counts: summary.counts,
        work_summary_label: summary.label,
        work_summary_live_label: summary.live_label,
        work_summary_live_detail: summary.live_detail,
        work_summary_includes_failure: summary.label_includes_failure,
        thought_duration_ms,
        work_duration_ms,
        turn_duration_ms,
        terminal_reply,
        last_assistant_reply,
        notices,
        compactions,
        live_segments,
        turn_diffs,
        has_error,
        has_unrecovered_error: full_turn_tool_summary.counts.unrecovered_failure_count > 0,
        has_active_item,
        started_at_ms,
        completed_at_ms,
        latest_activity_ms,
        latest_visible_progress_ms,
        trailing_activity_started_at_ms,
        fold_hint,
        display_segments,
        has_visible_body,
        fork_up_to_seq,
        footer_reply_text,
        effective_work_duration_ms,
    }
}

/// Returns true when a wakeup label represents a transient `Waiting for ...` state
/// (matches `/^waiting for\b/i` across Desktop, iOS, Android, and HarmonyOS).
pub fn is_waiting_wakeup_label(label: &str) -> bool {
    let trimmed = label.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    lower.strip_prefix("waiting for").is_some_and(|rest| {
        rest.chars()
            .next()
            .is_none_or(|c| !(c.is_ascii_alphanumeric() || c == '_'))
    })
}

/// Returns true when a wakeup segment should be hidden from the main conversation stream
/// across all clients (EN/ZH/JA transient waiting and background-task resume dividers).
pub fn is_hidden_wakeup_label(label: &str) -> bool {
    let trimmed = label.trim();
    if trimmed.is_empty() {
        return true;
    }
    if is_waiting_wakeup_label(trimmed) {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("resumed from background task")
        || trimmed.starts_with("已从后台任务恢复")
        || trimmed.starts_with("バックグラウンドタスクから再開")
}

fn segment_contributes_visible_body(seg: &TurnLiveSegmentView) -> bool {
    match seg {
        TurnLiveSegmentView::Wakeup { label, .. } => !is_hidden_wakeup_label(label),
        TurnLiveSegmentView::AgentMessage { item, .. } => matches!(
            item,
            TimelineItemView::AgentMessage {
                visibility: AgentMessageVisibility::InlineCard,
                ..
            }
        ),
        _ => true,
    }
}

fn record_segment_max_seq(seg: &TurnLiveSegmentView, record: &mut impl FnMut(u64)) {
    match seg {
        TurnLiveSegmentView::StepGroup { items, .. } => {
            for item in items {
                record(timeline_item_seq(item));
            }
        }
        TurnLiveSegmentView::AssistantMessage { item, .. }
        | TurnLiveSegmentView::AgentMessage { item, .. }
        | TurnLiveSegmentView::Notice { item, .. } => {
            record(timeline_item_seq(item));
        }
        TurnLiveSegmentView::Compaction { .. } | TurnLiveSegmentView::Wakeup { .. } => {}
    }
}

fn extract_non_empty_assistant_text(item: Option<&TimelineItemView>) -> Option<String> {
    match item {
        Some(TimelineItemView::AssistantMessage { text, .. }) => {
            let trimmed = text.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_string())
        }
        _ => None,
    }
}

fn turn_has_streaming_assistant_message(turn: &StageTurnView) -> bool {
    if matches!(
        turn.terminal_reply,
        Some(TimelineItemView::AssistantMessage {
            streaming: true,
            ..
        })
    ) || matches!(
        turn.last_assistant_reply,
        Some(TimelineItemView::AssistantMessage {
            streaming: true,
            ..
        })
    ) {
        return true;
    }
    let segs = turn
        .display_segments
        .as_deref()
        .unwrap_or(&turn.live_segments);
    segs.iter().rev().any(|seg| {
        matches!(
            seg,
            TurnLiveSegmentView::AssistantMessage {
                item: TimelineItemView::AssistantMessage {
                    streaming: true,
                    ..
                },
                ..
            }
        )
    })
}

/// Authoritative active-turn key resolution shared across Desktop, iOS, Android, and HarmonyOS.
/// Uses foreground-running status + awaiting-permission/question gates so `TurnFooter`,
/// `StageChangesBar`, and step disclosures never flicker between consecutive tool calls.
pub fn resolve_active_turn_key(
    turns: &[StageTurnView],
    agent: Option<&AgentCardView>,
    pending_permissions: &[TimelineItemView],
    pending_questions: &[TimelineItemView],
) -> Option<String> {
    resolve_active_turn_key_borrowed(turns, agent, pending_permissions, pending_questions)
}

pub(crate) fn resolve_active_turn_key_borrowed<T: std::borrow::Borrow<StageTurnView>>(
    turns: &[T],
    agent: Option<&AgentCardView>,
    pending_permissions: &[TimelineItemView],
    pending_questions: &[TimelineItemView],
) -> Option<String> {
    let last_turn = turns.last()?.borrow();
    if last_turn.key.is_empty() {
        return None;
    }
    let has_streaming = turn_has_streaming_assistant_message(last_turn);
    let Some(ag) = agent else {
        return (last_turn.has_active_item || has_streaming).then(|| last_turn.key.clone());
    };
    let is_bg_waiting = ag.is_background_waiting
        || ag.has_background_tasks
        || ag
            .status_label
            .trim()
            .to_ascii_lowercase()
            .starts_with("waiting");
    let is_fg_running = ag.is_running && !is_bg_waiting;
    let awaiting_gate = ag.is_awaiting_permission
        || matches!(
            ag.status,
            orbit_protocol::AgentStatus::AwaitingPermission { .. }
        )
        || !pending_permissions.is_empty()
        || !pending_questions.is_empty();
    let initializing = matches!(ag.status, orbit_protocol::AgentStatus::Initializing);
    if is_fg_running || awaiting_gate || initializing {
        return Some(last_turn.key.clone());
    }
    if !is_bg_waiting
        && !matches!(
            ag.status,
            orbit_protocol::AgentStatus::Closed | orbit_protocol::AgentStatus::Error { .. }
        )
        && has_streaming
    {
        return Some(last_turn.key.clone());
    }
    None
}

/// Returns the first index of the trailing unrecovered failure streak in `items`, or `None`
/// when every failed/denied tool call was recovered by a later completed call (or none failed).
/// Mirrors `findTrailingUnrecoveredFailureStartIndex` in `stage-step-group.tsx:136-153`.
pub fn find_trailing_unrecovered_failure_start(items: &[TimelineItemView]) -> Option<u32> {
    let mut trailing_start: Option<u32> = None;
    for (idx, item) in items.iter().enumerate() {
        if let TimelineItemView::ToolCall { status, .. } = item {
            match status {
                ToolCallStatus::Failed | ToolCallStatus::Denied => {
                    if trailing_start.is_none() {
                        trailing_start = u32::try_from(idx).ok();
                    }
                }
                ToolCallStatus::Completed => {
                    trailing_start = None;
                }
                ToolCallStatus::Running => {}
            }
        }
    }
    trailing_start
}

fn find_trailing_unrecovered_failure_start_refs(items: &[&TimelineItemView]) -> Option<u32> {
    let mut trailing_start: Option<u32> = None;
    for (idx, item) in items.iter().enumerate() {
        if let TimelineItemView::ToolCall { status, .. } = item {
            match status {
                ToolCallStatus::Failed | ToolCallStatus::Denied => {
                    if trailing_start.is_none() {
                        trailing_start = u32::try_from(idx).ok();
                    }
                }
                ToolCallStatus::Completed => {
                    trailing_start = None;
                }
                ToolCallStatus::Running => {}
            }
        }
    }
    trailing_start
}

fn compute_step_group_fold_hint(items: &[TimelineItemView]) -> TurnFoldHintView {
    let item_count = u32::try_from(items.len()).unwrap_or(u32::MAX);
    let hidden_count = if item_count > LONG_STEP_LIST_THRESHOLD {
        item_count.saturating_sub(RECENT_VISIBLE_STEP_COUNT)
    } else {
        0
    };
    TurnFoldHintView {
        threshold: LONG_STEP_LIST_THRESHOLD,
        recent_visible: RECENT_VISIBLE_STEP_COUNT,
        hidden_count,
        is_worked_only_foldable: false,
        trailing_failure_start: find_trailing_unrecovered_failure_start(items),
    }
}

fn build_coalesced_display_segments(
    live_segments: &[TurnLiveSegmentView],
) -> Option<Vec<TurnLiveSegmentView>> {
    let mut needs_coalesce = false;
    let mut prev_visible_wakeup: Option<String> = None;
    for seg in live_segments {
        match seg {
            TurnLiveSegmentView::AgentMessage {
                item:
                    TimelineItemView::AgentMessage {
                        visibility: AgentMessageVisibility::Hidden,
                        ..
                    },
                ..
            } => {
                needs_coalesce = true;
                break;
            }
            TurnLiveSegmentView::Wakeup { label, .. } => {
                if is_hidden_wakeup_label(label) {
                    needs_coalesce = true;
                    break;
                }
                let norm = label.trim().to_lowercase();
                if prev_visible_wakeup.as_deref() == Some(norm.as_str()) {
                    needs_coalesce = true;
                    break;
                }
                prev_visible_wakeup = Some(norm);
            }
            _ => {
                prev_visible_wakeup = None;
            }
        }
    }
    if !needs_coalesce {
        return None;
    }

    let mut coalesced: Vec<TurnLiveSegmentView> = Vec::with_capacity(live_segments.len());
    let mut next_work_ordinal: u32 = 0;

    for seg in live_segments {
        if matches!(
            seg,
            TurnLiveSegmentView::AgentMessage {
                item: TimelineItemView::AgentMessage {
                    visibility: AgentMessageVisibility::Hidden,
                    ..
                },
                ..
            }
        ) {
            continue;
        }
        if let TurnLiveSegmentView::Wakeup { label, .. } = seg {
            if is_hidden_wakeup_label(label) {
                continue;
            }
            let norm = label.trim().to_lowercase();
            if matches!(
                coalesced.last(),
                Some(TurnLiveSegmentView::Wakeup { label: prev, .. })
                    if prev.trim().to_lowercase() == norm
            ) {
                continue;
            }
        }
        match seg {
            TurnLiveSegmentView::StepGroup {
                items,
                thought_duration_ms,
                work_duration_ms,
                started_at_ms,
                latest_activity_ms,
                has_following_content,
                has_running_step,
                ..
            } => {
                if let Some(TurnLiveSegmentView::StepGroup {
                    items: prev_items,
                    summary: prev_summary,
                    thought_duration_ms: prev_thought_ms,
                    work_duration_ms: prev_work_ms,
                    started_at_ms: prev_started_at,
                    latest_activity_ms: prev_latest_activity,
                    has_following_content: prev_has_following,
                    has_running_step: prev_has_running,
                    fold_hint: prev_fold_hint,
                    ..
                }) = coalesced.last_mut()
                {
                    prev_items.extend(items.iter().cloned());
                    let merged_thought = match (*prev_thought_ms, *thought_duration_ms) {
                        (Some(a), Some(b)) => Some(a.saturating_add(b)),
                        (Some(a), None) => Some(a),
                        (None, Some(b)) => Some(b),
                        (None, None) => None,
                    };
                    *prev_thought_ms = merged_thought;
                    *prev_work_ms = match (*prev_work_ms, *work_duration_ms) {
                        (Some(a), Some(b)) => Some(a.saturating_add(b)),
                        (Some(a), None) => Some(a),
                        (None, Some(b)) => Some(b),
                        (None, None) => None,
                    };
                    if let Some(ts) = *started_at_ms {
                        *prev_started_at = Some(prev_started_at.map_or(ts, |prev| prev.min(ts)));
                    }
                    if let Some(ts) = *latest_activity_ms {
                        *prev_latest_activity =
                            Some(prev_latest_activity.map_or(ts, |prev| prev.max(ts)));
                    }
                    *prev_has_running = *prev_has_running || *has_running_step;
                    *prev_has_following = *has_following_content;
                    *prev_summary = summarize_work_items(prev_items, merged_thought);
                    *prev_fold_hint = Some(compute_step_group_fold_hint(prev_items));
                } else {
                    let mut cloned = seg.clone();
                    if let TurnLiveSegmentView::StepGroup {
                        work_ordinal,
                        fold_hint,
                        items: cloned_items,
                        ..
                    } = &mut cloned
                    {
                        *work_ordinal = next_work_ordinal;
                        next_work_ordinal = next_work_ordinal.saturating_add(1);
                        *fold_hint = Some(compute_step_group_fold_hint(cloned_items));
                    }
                    coalesced.push(cloned);
                }
            }
            other => coalesced.push(other.clone()),
        }
    }

    Some(coalesced)
}

fn normalize_tool_leaf(tool_name: &str) -> String {
    let lower = tool_name.trim().to_ascii_lowercase();
    let without_run = if let Some(rest) = lower.strip_prefix("run") {
        if rest.starts_with(char::is_whitespace) {
            rest.trim_start()
        } else {
            lower.as_str()
        }
    } else {
        lower.as_str()
    };
    let last_part = without_run
        .split("__")
        .last()
        .unwrap_or(without_run)
        .rsplit([':', '/', '.'])
        .next()
        .unwrap_or(without_run)
        .trim();
    let mut leaf = String::with_capacity(last_part.len());
    let mut prev_ws = false;
    for ch in last_part.chars() {
        if ch.is_whitespace() {
            if !prev_ws {
                leaf.push('_');
                prev_ws = true;
            }
        } else {
            leaf.push(ch);
            prev_ws = false;
        }
    }
    leaf
}

fn is_timer_tool_name(tool_name: &str) -> bool {
    matches!(
        normalize_tool_leaf(tool_name).as_str(),
        "schedule" | "orbit_timer" | "mcp_orbit_orbit_timer" | "schedule_wakeup"
    )
}

/// Classifies promoted session-level state-change milestone tool calls (`handoff_worktree`),
/// mirroring `classifyStateChangeMilestoneTool` in `turn-delegation-split.ts`.
pub fn is_promoted_state_change_milestone(item: &TimelineItemView) -> bool {
    let TimelineItemView::ToolCall { detail, .. } = item else {
        return false;
    };
    let ToolCallDetail::Generic { tool_name, .. } = detail else {
        return false;
    };
    let leaf = normalize_tool_leaf(tool_name);
    leaf == "handoff_worktree" || leaf == "mcp_orbit_handoff_worktree"
}

/// Computes deterministic folding and trailing-failure hints for a stage turn.
pub fn compute_turn_fold_hint(
    live_segments: &[TurnLiveSegmentView],
    has_active_item: bool,
) -> TurnFoldHintView {
    // Coalesce visible segments by suppressing `AgentMessageVisibility::Hidden` items
    // and joining adjacent `StepGroup`s (matching Desktop `coalescePeerFinishes`).
    enum CoalescedSeg<'a> {
        Steps {
            items: Vec<&'a TimelineItemView>,
            action_steps: u32,
        },
        Assistant {
            text: &'a str,
            streaming: bool,
        },
        Other,
    }

    let mut visible: Vec<CoalescedSeg<'_>> = Vec::with_capacity(live_segments.len());
    for seg in live_segments {
        match seg {
            TurnLiveSegmentView::AgentMessage {
                item: TimelineItemView::AgentMessage { visibility, .. },
                ..
            } if *visibility == AgentMessageVisibility::Hidden => {
                continue;
            }
            TurnLiveSegmentView::Wakeup { label, .. } if is_hidden_wakeup_label(label) => {
                continue;
            }
            TurnLiveSegmentView::StepGroup { items, summary, .. } => {
                if let Some(CoalescedSeg::Steps {
                    items: prev_items,
                    action_steps,
                }) = visible.last_mut()
                {
                    prev_items.extend(items.iter());
                    *action_steps = action_steps.saturating_add(summary.counts.action_steps);
                } else {
                    visible.push(CoalescedSeg::Steps {
                        items: items.iter().collect(),
                        action_steps: summary.counts.action_steps,
                    });
                }
            }
            TurnLiveSegmentView::AssistantMessage {
                item:
                    TimelineItemView::AssistantMessage {
                        text, streaming, ..
                    },
                ..
            } => {
                visible.push(CoalescedSeg::Assistant {
                    text: text.as_str(),
                    streaming: *streaming,
                });
            }
            _ => {
                visible.push(CoalescedSeg::Other);
            }
        }
    }

    let has_settled_final_assistant = !has_active_item
        && visible.len() >= 2
        && matches!(
            visible.last(),
            Some(CoalescedSeg::Assistant {
                text,
                streaming: false,
            }) if !text.trim().is_empty()
        );

    let mut is_worked_only_foldable = false;
    let mut worked_refs: Vec<&TimelineItemView> = Vec::new();
    if has_settled_final_assistant {
        let pre_final = &visible[..visible.len() - 1];
        let mut all_pure_steps = true;
        let mut total_action_steps: u32 = 0;
        for seg in pre_final {
            match seg {
                CoalescedSeg::Steps {
                    items,
                    action_steps,
                } => {
                    if items
                        .iter()
                        .any(|it| is_promoted_state_change_milestone(it))
                    {
                        all_pure_steps = false;
                        break;
                    }
                    total_action_steps = total_action_steps.saturating_add(*action_steps);
                    worked_refs.extend(items.iter().copied());
                }
                _ => {
                    all_pure_steps = false;
                    break;
                }
            }
        }
        if all_pure_steps && !worked_refs.is_empty() && total_action_steps > 0 {
            is_worked_only_foldable = true;
        } else {
            worked_refs.clear();
        }
    }

    let hint_refs: &[&TimelineItemView] = if is_worked_only_foldable {
        &worked_refs
    } else {
        visible
            .iter()
            .rev()
            .find_map(|seg| match seg {
                CoalescedSeg::Steps { items, .. } if !items.is_empty() => Some(items.as_slice()),
                _ => None,
            })
            .unwrap_or(&[])
    };

    let item_count = u32::try_from(hint_refs.len()).unwrap_or(u32::MAX);
    let hidden_count = if item_count > LONG_STEP_LIST_THRESHOLD {
        item_count.saturating_sub(RECENT_VISIBLE_STEP_COUNT)
    } else {
        0
    };
    let trailing_failure_start = find_trailing_unrecovered_failure_start_refs(hint_refs);

    TurnFoldHintView {
        threshold: LONG_STEP_LIST_THRESHOLD,
        recent_visible: RECENT_VISIBLE_STEP_COUNT,
        hidden_count,
        is_worked_only_foldable,
        trailing_failure_start,
    }
}

fn unescape_basic_xml_entities(input: &str) -> String {
    if !input.contains('&') {
        return input.to_string();
    }
    input
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
}

fn strip_leading_protocol_envelopes(raw: &str) -> (String, Option<String>, bool) {
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    let mut rest = normalized.trim();
    let mut workflow_cmd: Option<String> = None;
    let mut stripped = false;
    const TAGS: &[(&str, &str)] = &[
        ("orbit-context", "</orbit-context>"),
        ("orbit-workspace", "</orbit-workspace>"),
        ("orbit-workspace-delta", "</orbit-workspace-delta>"),
        ("orbit-fleet-state", "</orbit-fleet-state>"),
        ("orbit-fleet-delta", "</orbit-fleet-delta>"),
        ("WORKSPACE_RULES", "</WORKSPACE_RULES>"),
        ("WORKFLOW_INSTRUCTION", "</WORKFLOW_INSTRUCTION>"),
        ("ATTACHED_CONTEXT", "</ATTACHED_CONTEXT>"),
    ];

    while rest.starts_with('<') {
        let mut matched = false;
        for &(tag_name, close_tag) in TAGS {
            let Some(after_lt) = rest.strip_prefix('<') else {
                break;
            };
            let Some(after_name) = after_lt.strip_prefix(tag_name) else {
                continue;
            };
            if !after_name.starts_with(['>', ' ', '\n', '\t']) {
                continue;
            }
            if let Some(close_idx) = rest.find(close_tag) {
                let block = &rest[..close_idx];
                if tag_name == "WORKFLOW_INSTRUCTION"
                    && let Some((opening, _)) = block.split_once('>')
                    && let Some((_, after_cmd)) = opening.split_once("command=\"")
                    && let Some((cmd_val, _)) = after_cmd.split_once('"')
                {
                    let trimmed_cmd = cmd_val.trim();
                    if !trimmed_cmd.is_empty() {
                        workflow_cmd = Some(trimmed_cmd.to_string());
                    }
                }
                rest = rest[close_idx + close_tag.len()..].trim_start();
            } else {
                // Unclosed trailing pure-protocol block
                rest = "";
            }
            stripped = true;
            matched = true;
            break;
        }
        if !matched {
            break;
        }
    }

    if let Some(after_open) = rest.strip_prefix("<USER_REQUEST>")
        && let Some(inner) = after_open.strip_suffix("</USER_REQUEST>")
    {
        rest = inner.trim();
        stripped = true;
    }

    (rest.trim().to_string(), workflow_cmd, stripped)
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OrbitSystemEnvelopeMeta {
    pub kind: Option<String>,
    pub source_agent_id: Option<String>,
    pub source_host_id: Option<String>,
    pub source_title: Option<String>,
    pub event: Option<String>,
}

/// Extracts metadata attributes from a leading `<orbit-system ...>` envelope (matching Desktop
/// `parseOrbitSystemEnvelope` in `agent-message-clean.ts:220-257`, including spaces around `=`).
pub fn parse_orbit_system_envelope_meta(raw: &str) -> Option<OrbitSystemEnvelopeMeta> {
    let (after_leading, _, _) = strip_leading_protocol_envelopes(raw);
    if !after_leading
        .get(..13)
        .is_some_and(|p| p.eq_ignore_ascii_case("<orbit-system"))
    {
        return None;
    }
    if !after_leading
        .as_bytes()
        .get(13)
        .is_some_and(|b| matches!(b, b'>' | b' ' | b'\n' | b'\t' | b'\r'))
    {
        return None;
    }
    let gt = after_leading.find('>')?;
    let opening = &after_leading[13..gt];
    Some(OrbitSystemEnvelopeMeta {
        kind: parse_orbit_system_attr(opening, "kind"),
        source_agent_id: parse_orbit_system_attr(opening, "source-agent-id"),
        source_host_id: parse_orbit_system_attr(opening, "source-host-id"),
        source_title: parse_orbit_system_attr(opening, "source-agent-title"),
        event: parse_orbit_system_attr(opening, "event"),
    })
}

fn parse_orbit_system_attr(opening: &str, key: &str) -> Option<String> {
    let bytes = opening.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        let name_start = i;
        while i < bytes.len()
            && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'-' || bytes[i] == b'_')
        {
            i += 1;
        }
        let name = &opening[name_start..i];
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() || bytes[i] != b'=' {
            if i == name_start {
                i += 1;
            }
            continue;
        }
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() || bytes[i] != b'"' {
            continue;
        }
        i += 1;
        let val_start = i;
        while i < bytes.len() && bytes[i] != b'"' {
            i += 1;
        }
        let val = &opening[val_start..i];
        if i < bytes.len() && bytes[i] == b'"' {
            i += 1;
        }
        if name == key {
            let unescaped = unescape_basic_xml_entities(val);
            let trimmed = unescaped.trim();
            return if trimmed.is_empty() {
                None
            } else {
                Some(trimmed.to_string())
            };
        }
    }
    None
}

fn strip_permission_request_xml(input: &str) -> (String, bool) {
    let mut current = input.to_string();
    let mut changed = false;
    loop {
        let lower = current.to_ascii_lowercase();
        let mut search_from = 0usize;
        let mut found_start: Option<usize> = None;
        while let Some(rel) = lower[search_from..].find("<permission-request") {
            let abs = search_from + rel;
            let after_idx = abs + "<permission-request".len();
            // Enforce `\b` word boundary so `<permission-requested>` is NEVER truncated.
            let is_word_boundary = lower
                .as_bytes()
                .get(after_idx)
                .is_none_or(|b| !(b.is_ascii_alphanumeric() || *b == b'-' || *b == b'_'));
            if is_word_boundary {
                found_start = Some(abs);
                break;
            }
            search_from = after_idx;
        }
        let Some(start) = found_start else {
            break;
        };
        changed = true;
        if let Some(rel_end) = lower[start..].find("</permission-request>") {
            let end = start + rel_end + "</permission-request>".len();
            let mut next = String::with_capacity(current.len());
            next.push_str(&current[..start]);
            next.push_str(&current[end..]);
            current = next;
        } else {
            current.truncate(start);
            break;
        }
    }
    (current.trim().to_string(), changed)
}

fn strip_agent_header_prefix_line(line: &str) -> Option<&str> {
    let trimmed = line.trim();
    let rest = trimmed
        .strip_prefix("Agent ")
        .or_else(|| trimmed.strip_prefix("agent "))?;
    let mut idx = 0usize;
    let bytes = rest.as_bytes();
    while idx < bytes.len() && !bytes[idx].is_ascii_whitespace() {
        idx += 1;
    }
    if idx == 0 {
        return None;
    }
    let mut tail = rest[idx..].trim_start();
    if tail.starts_with('(') {
        let close_paren = tail.find(')')?;
        tail = tail[close_paren + 1..].trim_start();
    }
    let lower = tail.to_ascii_lowercase();
    for verb in [
        "finished",
        "completed",
        "failed",
        "canceled",
        "cancelled",
        "stopped",
        "errored",
        "exited",
        "needs permission",
    ] {
        if let Some(after_verb) = lower.strip_prefix(verb) {
            let after_orig = &tail[verb.len()..];
            if after_verb.is_empty() || after_verb == "." {
                return Some("");
            }
            if let Some(after_dot) = after_orig.strip_prefix('.') {
                return Some(after_dot.trim_start());
            }
        }
    }
    None
}

fn is_agent_failed_header_line(line: &str) -> bool {
    let trimmed = line.trim();
    let lower = trimmed.to_ascii_lowercase();
    let Some(rest) = lower.strip_prefix("agent ") else {
        return false;
    };
    let mut idx = 0usize;
    let bytes = rest.as_bytes();
    while idx < bytes.len() && !bytes[idx].is_ascii_whitespace() {
        idx += 1;
    }
    if idx == 0 {
        return false;
    }
    let mut tail = rest[idx..].trim_start();
    if tail.starts_with('(') {
        let Some(close_paren) = tail.rfind(')') else {
            return false;
        };
        tail = tail[close_paren + 1..].trim_start();
    }
    tail.starts_with("failed.") || tail.starts_with("errored.")
}

/// Strips Orbit internal envelope / notification boilerplate (`<orbit-system>`,
/// `Agent ... finished.`, `Host: ...`, `<agent-response>`, `<permission-request>`,
/// and internal truncation footers), matching `extractCleanAgentMessageBody` in
/// `apps/desktop/src/lib/agent-message-clean.ts`.
pub fn extract_clean_agent_message_body(raw: &str) -> String {
    if raw.trim().is_empty() {
        return String::new();
    }
    let mut text = raw.replace("\r\n", "\n").replace('\r', "\n");
    text = text.trim().to_string();

    // 1. Unwrap `<orbit-system ...>...</orbit-system>` envelope if present.
    let lower = text.to_ascii_lowercase();
    if lower.starts_with("<orbit-system")
        && let Some(open_end) = text.find('>')
    {
        let inner = &text[open_end + 1..];
        let inner_trimmed = inner.trim_end();
        let inner_lower = inner_trimmed.to_ascii_lowercase();
        let stripped = if inner_lower.ends_with("</orbit-system>") {
            &inner_trimmed[..inner_trimmed.len() - "</orbit-system>".len()]
        } else {
            inner_trimmed
        };
        text = unescape_basic_xml_entities(stripped).trim().to_string();
    } else if lower.contains("<orbit-system") || lower.contains("</orbit-system>") {
        let mut cleaned = String::with_capacity(text.len());
        let mut cur = text.as_str();
        while let Some(pos) = cur.to_ascii_lowercase().find("<orbit-system") {
            cleaned.push_str(&cur[..pos]);
            if let Some(gt) = cur[pos..].find('>') {
                cur = &cur[pos + gt + 1..];
            } else {
                cur = "";
                break;
            }
        }
        cleaned.push_str(cur);
        text = cleaned
            .replace("</orbit-system>", "")
            .replace("</ORBIT-SYSTEM>", "")
            .trim()
            .to_string();
    }

    // 2. Remove `<permission-request>...</permission-request>` blocks.
    let (without_perm, _) = strip_permission_request_xml(&text);
    text = without_perm;

    // 3. Extract `<agent-response>` payload while keeping preceding `Error: ...` lines.
    let lower_after_perm = text.to_ascii_lowercase();
    if let Some(open_pos) = lower_after_perm.find("<agent-response")
        && let Some(rel_gt) = text[open_pos..].find('>')
    {
        let before = &text[..open_pos];
        let after_open = &text[open_pos + rel_gt + 1..];
        let close_pos = after_open.to_ascii_lowercase().find("</agent-response>");
        let response_inner = match close_pos {
            Some(idx) => after_open[..idx].trim(),
            None => after_open.trim(),
        };
        let error_lines: Vec<&str> = before
            .lines()
            .map(str::trim)
            .filter(|line| {
                line.len() > 6
                    && line
                        .get(..6)
                        .is_some_and(|p| p.eq_ignore_ascii_case("error:"))
                    && !line[6..].trim().is_empty()
            })
            .collect();
        let mut parts: Vec<String> = Vec::new();
        if !error_lines.is_empty() {
            parts.push(error_lines.join("\n"));
        }
        if !response_inner.is_empty() {
            parts.push(response_inner.to_string());
        }
        text = parts.join("\n\n").trim().to_string();
    } else {
        // Strip orphaned `</agent-response>` tags and leading boilerplate headers.
        text = text
            .replace("</agent-response>", "")
            .replace("</AGENT-RESPONSE>", "")
            .trim()
            .to_string();
        let lines: Vec<&str> = text.lines().collect();
        let mut cursor = 0usize;
        let mut stripped_header = false;
        while cursor < lines.len() {
            let trimmed = lines[cursor].trim();
            if trimmed.is_empty() {
                cursor += 1;
                continue;
            }
            if !stripped_header
                && strip_agent_header_prefix_line(trimmed).is_some_and(|rest| rest.is_empty())
            {
                stripped_header = true;
                cursor += 1;
                continue;
            }
            if stripped_header
                && trimmed
                    .get(..5)
                    .is_some_and(|p| p.eq_ignore_ascii_case("host:"))
                && !trimmed[5..].trim().is_empty()
                && !trimmed[5..].trim().contains(char::is_whitespace)
            {
                cursor += 1;
                continue;
            }
            if stripped_header {
                let low = trimmed.to_ascii_lowercase();
                if low.starts_with("respond with `respond_to_permission`")
                    || low.starts_with("respond with respond_to_permission")
                {
                    cursor += 1;
                    continue;
                }
            }
            break;
        }
        text = lines[cursor..].join("\n").trim().to_string();
        if !stripped_header
            && let Some(inline_rest) = strip_agent_header_prefix_line(&text)
            && !inline_rest.is_empty()
        {
            text = inline_rest.trim().to_string();
        }
    }

    // 4. Strip trailing `[truncated N chars; use get_agent_activity ...]` hint.
    let lower_trunc = text.to_ascii_lowercase();
    if let Some(bracket_pos) = lower_trunc.rfind("[truncated ")
        && lower_trunc[bracket_pos..].contains("use get_agent_activity")
        && lower_trunc[bracket_pos..].trim_end().ends_with(']')
    {
        let without = text[..bracket_pos].trim_end();
        text = if !without.is_empty() && !without.ends_with("...") && !without.ends_with('…') {
            format!("{without}…")
        } else {
            without.to_string()
        };
    }

    while text.contains("\n\n\n") {
        text = text.replace("\n\n\n", "\n\n");
    }
    text.trim().to_string()
}

/// Classifies an incoming `AgentMessage` into its 3 visibility states and cleaned display text,
/// mirroring `isDirectAgentPromptBubble` / `isTimelineAgentMessageHidden` in
/// `apps/desktop/src/lib/turn-delegation-split.ts:71-103`.
pub fn classify_agent_message(
    kind: AgentMessageKind,
    raw_text: &str,
    event: Option<&str>,
    has_permission_context: bool,
) -> (AgentMessageVisibility, Option<String>) {
    let clean_body = extract_clean_agent_message_body(raw_text);
    let clean_body_opt = (!clean_body.is_empty()).then_some(clean_body.clone());

    if kind == AgentMessageKind::Heartbeat && !has_permission_context {
        let is_conditional_timer = event
            .is_some_and(|e| e.trim().eq_ignore_ascii_case("conditional_timer"))
            || raw_text.trim_start().starts_with("[Conditional Timer ");
        if is_conditional_timer {
            return (AgentMessageVisibility::Hidden, clean_body_opt);
        }
        return (AgentMessageVisibility::InlineCard, clean_body_opt);
    }

    if kind == AgentMessageKind::Heartbeat || has_permission_context {
        return (AgentMessageVisibility::InlineCard, clean_body_opt);
    }

    if kind == AgentMessageKind::FinishNotification {
        let norm_event = event.unwrap_or("").trim().to_ascii_lowercase();
        let failed = matches!(norm_event.as_str(), "failed" | "error" | "errored")
            || raw_text.lines().any(is_agent_failed_header_line)
            || clean_body.lines().any(|line| {
                let t = line.trim_start();
                t.get(..6).is_some_and(|p| p.eq_ignore_ascii_case("error:"))
                    || t.get(..7)
                        .is_some_and(|p| p.eq_ignore_ascii_case("failed:"))
            });
        let vis = if failed {
            AgentMessageVisibility::InlineCard
        } else {
            AgentMessageVisibility::Hidden
        };
        return (vis, clean_body_opt);
    }

    if kind == AgentMessageKind::DirectMessage {
        let (clean_direct, is_noise) = extract_direct_agent_message_clean_text(raw_text, event);
        if !is_noise && !clean_direct.is_empty() {
            return (
                AgentMessageVisibility::DirectPromptBubble,
                Some(clean_direct),
            );
        }
        return (AgentMessageVisibility::Hidden, None);
    }

    (AgentMessageVisibility::Hidden, None)
}

fn extract_direct_agent_message_clean_text(raw: &str, meta_event: Option<&str>) -> (String, bool) {
    if raw.trim().is_empty() {
        return (String::new(), true);
    }
    let (after_leading, _, _) = strip_leading_protocol_envelopes(raw);
    let mut env_kind: Option<String> = None;
    let mut env_event: Option<String> = None;
    let mut clean_text = if after_leading
        .get(..13)
        .is_some_and(|p| p.eq_ignore_ascii_case("<orbit-system"))
        && after_leading
            .as_bytes()
            .get(13)
            .is_some_and(|b| matches!(b, b'>' | b' ' | b'\n' | b'\t' | b'\r'))
        && let Some(gt) = after_leading.find('>')
    {
        let opening = &after_leading[13..gt];
        env_kind = parse_orbit_system_attr(opening, "kind");
        env_event = parse_orbit_system_attr(opening, "event");
        let inner = after_leading[gt + 1..].trim_end();
        let inner_stripped = if inner.to_ascii_lowercase().ends_with("</orbit-system>") {
            &inner[..inner.len() - "</orbit-system>".len()]
        } else {
            inner
        };
        let unescaped = unescape_basic_xml_entities(inner_stripped);
        let (body, _, _) = strip_leading_protocol_envelopes(&unescaped);
        body
    } else {
        after_leading
    };

    let effective_event = meta_event
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_ascii_lowercase)
        .or_else(|| env_event.map(|e| e.to_ascii_lowercase()))
        .unwrap_or_default();

    if matches!(
        env_kind.as_deref(),
        Some("agent-notification" | "heartbeat")
    ) || matches!(
        effective_event.as_str(),
        "finished"
            | "completed"
            | "canceled"
            | "cancelled"
            | "stopped"
            | "heartbeat"
            | "finish_notification"
    ) {
        return (String::new(), true);
    }

    if clean_text
        .to_ascii_lowercase()
        .contains("<permission-request")
    {
        let (stripped, _) = strip_permission_request_xml(&clean_text);
        clean_text = stripped;
    }

    let trimmed = clean_text.trim();
    if trimmed.is_empty() {
        (String::new(), true)
    } else {
        (trimmed.to_string(), false)
    }
}

/// Cleans a `UserPrompt` into `(display_text, slash_directive)`, stripping Orbit protocol
/// envelopes and legacy attachment/diff wrappers while extracting leading slash directives.
pub fn clean_user_prompt_presentation(
    raw: &str,
    badges: &[orbit_protocol::PromptBadge],
) -> (String, Option<String>) {
    let (display_text, directive, _) = clean_user_prompt_presentation_with_badges(raw, badges);
    (display_text, directive)
}

/// Cleans a `UserPrompt` into `(display_text, slash_directive, inferred_badges)`.
/// Existing `badges` are never mutated; when `badges` is empty and exact legacy attachment/diff
/// wrapper lines are stripped, `inferred_badges` preserves their visible metadata.
pub fn clean_user_prompt_presentation_with_badges(
    raw: &str,
    badges: &[orbit_protocol::PromptBadge],
) -> (String, Option<String>, Vec<orbit_protocol::PromptBadge>) {
    const LEGACY_PLAN_PREFIX: &str = "Analyze the relevant codebase and propose a concise step-by-step plan before making edits:";
    const LEGACY_REVIEW_PROMPT: &str = "Review the uncommitted working tree changes for bugs, edge cases, and architectural consistency.";

    let badge_slash = badges
        .iter()
        .find(|b| b.kind == "slash" && !b.label.trim().is_empty())
        .map(|b| normalize_slash_directive(&b.label));

    let (mut working, mut directive, _) = strip_leading_protocol_envelopes(raw);
    if working
        .get(..13)
        .is_some_and(|p| p.eq_ignore_ascii_case("<orbit-system"))
    {
        let (direct_text, is_noise) = extract_direct_agent_message_clean_text(&working, None);
        if is_noise {
            return (String::new(), badge_slash.or(directive), Vec::new());
        }
        working = direct_text;
    }

    let mut inferred_badges: Vec<orbit_protocol::PromptBadge> = Vec::new();
    if badges.is_empty() {
        let (stripped, legacy_badges) = strip_legacy_user_prompt_wrappers_with_badges(&working);
        working = stripped;
        inferred_badges = legacy_badges;
        if let Some(after) = working.strip_prefix(LEGACY_PLAN_PREFIX) {
            working = after.trim().to_string();
            if directive.is_none() {
                directive = Some("/plan".to_string());
            }
        } else if working == LEGACY_REVIEW_PROMPT {
            working.clear();
            if directive.is_none() {
                directive = Some("/review".to_string());
            }
        }
    }

    let mut final_directive =
        badge_slash.or_else(|| directive.map(|d| normalize_slash_directive(&d)));

    // Escaped leading slash (`\/goal ...`) stays verbatim as plain text (not a directive).
    if let Some(after_escape) = working.strip_prefix("\\/") {
        return (format!("/{after_escape}"), final_directive, inferred_badges);
    }

    if let Some((cmd, rest)) = extract_leading_slash_command(&working) {
        match final_directive.as_deref() {
            None => {
                final_directive = Some(cmd);
                working = rest;
            }
            Some(existing) if existing.eq_ignore_ascii_case(&cmd) => {
                working = rest;
            }
            Some(_) => {}
        }
    }

    (working.trim().to_string(), final_directive, inferred_badges)
}

fn normalize_slash_directive(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.starts_with('/') {
        trimmed.to_string()
    } else {
        format!("/{trimmed}")
    }
}

fn extract_leading_slash_command(text: &str) -> Option<(String, String)> {
    let trimmed = text.trim_start();
    let after_slash = trimmed.strip_prefix('/')?;
    let mut end = 0usize;
    for (idx, ch) in after_slash.char_indices() {
        if ch.is_whitespace() {
            break;
        }
        if idx == 0 && !ch.is_ascii_alphabetic() {
            return None;
        }
        if !(ch.is_ascii_alphanumeric() || ch == '-' || ch == '_') {
            return None;
        }
        end = idx + ch.len_utf8();
    }
    if end == 0 {
        return None;
    }
    let cmd = format!("/{}", &after_slash[..end]);
    let rest = after_slash[end..].trim().to_string();
    Some((cmd, rest))
}

fn parse_single_backtick_path(after_colon: &str) -> Option<&str> {
    let trimmed = after_colon.trim();
    let inner = trimmed.strip_prefix('`')?.strip_suffix('`')?;
    if inner.is_empty() || inner.contains('`') {
        return None;
    }
    Some(inner)
}

fn parse_referenced_workspace_files_list(after_colon: &str) -> Option<Vec<&str>> {
    let trimmed = after_colon.trim();
    if trimmed.is_empty() {
        return None;
    }
    let mut paths: Vec<&str> = Vec::new();
    for segment in trimmed.split(',') {
        let token = segment.trim();
        let inner = token.strip_prefix('`')?.strip_suffix('`')?;
        if inner.is_empty() || inner.contains('`') {
            return None;
        }
        let cleaned = inner.strip_prefix('@').unwrap_or(inner);
        if cleaned.is_empty() {
            return None;
        }
        paths.push(cleaned);
    }
    if paths.is_empty() { None } else { Some(paths) }
}

fn path_basename(raw_path: &str) -> String {
    raw_path
        .rsplit(['/', '\\'])
        .find(|seg| !seg.is_empty())
        .unwrap_or(raw_path)
        .to_string()
}

fn strip_legacy_user_prompt_wrappers_with_badges(
    input: &str,
) -> (String, Vec<orbit_protocol::PromptBadge>) {
    let lines: Vec<&str> = input.lines().collect();
    let mut kept: Vec<&str> = Vec::with_capacity(lines.len());
    let mut inferred_badges: Vec<orbit_protocol::PromptBadge> = Vec::new();
    let mut i = 0usize;
    while i < lines.len() {
        let line = lines[i];
        let trimmed = line.trim();
        let single_attach: Option<(&str, &str)> = trimmed
            .strip_prefix("Attached image file:")
            .map(|r| ("image", r))
            .or_else(|| {
                trimmed
                    .strip_prefix("Attached PDF file:")
                    .map(|r| ("pdf", r))
            })
            .or_else(|| {
                trimmed
                    .strip_prefix("Attached audio file:")
                    .map(|r| ("audio", r))
            })
            .or_else(|| {
                trimmed
                    .strip_prefix("Attached video file:")
                    .map(|r| ("video", r))
            })
            .or_else(|| trimmed.strip_prefix("Attached file:").map(|r| ("file", r)));
        if let Some((kind, after_colon)) = single_attach
            && let Some(raw_path) = parse_single_backtick_path(after_colon)
        {
            inferred_badges.push(orbit_protocol::PromptBadge {
                kind: kind.to_string(),
                label: path_basename(raw_path),
                path: Some(raw_path.to_string()),
            });
            i += 1;
            continue;
        }
        if let Some(after_colon) = trimmed.strip_prefix("Referenced workspace files:")
            && let Some(paths) = parse_referenced_workspace_files_list(after_colon)
        {
            for raw_path in paths {
                inferred_badges.push(orbit_protocol::PromptBadge {
                    kind: "file".to_string(),
                    label: path_basename(raw_path),
                    path: Some(raw_path.to_string()),
                });
            }
            i += 1;
            continue;
        }
        if trimmed.starts_with('>') {
            let after_gt = trimmed.trim_start_matches('>').trim_start();
            let lower_after = after_gt.to_ascii_lowercase();
            if lower_after == "context: inspect staged git changes."
                || lower_after == "context: inspect working tree git changes."
            {
                inferred_badges.push(orbit_protocol::PromptBadge {
                    kind: "git_diff".to_string(),
                    label: if lower_after.contains("staged") {
                        "Staged Diff".to_string()
                    } else {
                        "Working Tree Diff".to_string()
                    },
                    path: None,
                });
                i += 1;
                continue;
            }
            let fence_line = lines.get(i + 1).map(|l| l.trim()).unwrap_or("");
            let matches_diff_fence = (after_gt == "Working Tree Diff:"
                || after_gt == "Staged Diff:")
                && fence_line == "```diff";
            let matches_terminal_fence = after_gt.ends_with("lines:")
                && !after_gt[..after_gt.len() - 1].contains(':')
                && fence_line == "```text";
            let matches_ref_fence = after_gt.starts_with("Reference `")
                && after_gt.ends_with("`:")
                && fence_line.starts_with("```");
            if matches_diff_fence || matches_terminal_fence || matches_ref_fence {
                if matches_diff_fence {
                    inferred_badges.push(orbit_protocol::PromptBadge {
                        kind: "git_diff".to_string(),
                        label: after_gt.trim_end_matches(':').to_string(),
                        path: None,
                    });
                } else if matches_terminal_fence {
                    inferred_badges.push(orbit_protocol::PromptBadge {
                        kind: "terminal".to_string(),
                        label: after_gt.trim_end_matches(':').trim().to_string(),
                        path: None,
                    });
                } else if matches_ref_fence
                    && let Some(loc) = after_gt
                        .strip_prefix("Reference `")
                        .and_then(|s| s.strip_suffix("`:"))
                {
                    inferred_badges.push(orbit_protocol::PromptBadge {
                        kind: "quote".to_string(),
                        label: path_basename(loc),
                        path: Some(loc.to_string()),
                    });
                }
                i += 2;
                while i < lines.len() && !lines[i].trim().starts_with("```") {
                    i += 1;
                }
                if i < lines.len() {
                    i += 1;
                }
                continue;
            }
        }
        kept.push(line);
        i += 1;
    }
    (kept.join("\n").trim().to_string(), inferred_badges)
}

fn build_live_segments(
    body_items: &[TimelineItemView],
    fallback_start_ms: Option<i64>,
    is_compaction_command: bool,
) -> Vec<TurnLiveSegmentView> {
    let mut raw_segments: Vec<TurnLiveSegmentView> = Vec::new();
    let mut step_buf: Vec<TimelineItemView> = Vec::new();
    let mut work_ordinal_counter: u32 = 0;

    let mut flush_steps = |raw_segments: &mut Vec<TurnLiveSegmentView>,
                           step_buf: &mut Vec<TimelineItemView>,
                           has_following_content: bool,
                           following_item: Option<&TimelineItemView>| {
        if step_buf.is_empty() {
            return;
        }
        let first_seq = timeline_item_seq(&step_buf[0]);
        let has_running_step = step_buf.iter().any(|it| {
            matches!(
                it,
                TimelineItemView::ToolCall {
                    status: ToolCallStatus::Running,
                    ..
                }
            )
        });
        let thought_ms = compute_thought_duration_ms(step_buf, following_item);
        let started_at_ms = step_buf
            .iter()
            .find_map(timeline_item_timestamp_ms)
            .or_else(|| {
                raw_segments
                    .is_empty()
                    .then_some(fallback_start_ms)
                    .flatten()
            });
        let latest_activity_ms = step_buf.iter().rev().find_map(timeline_item_timestamp_ms);
        let end_ms = following_item
            .and_then(timeline_item_timestamp_ms)
            .or(latest_activity_ms);
        let work_duration_ms = match (started_at_ms, end_ms) {
            (Some(s), Some(e)) if e - s >= 1000 => Some(e - s),
            _ => None,
        };
        let items = std::mem::take(step_buf);
        let group_key = format!("steps-{}", stable_timeline_item_key(&items[0]));
        let summary = summarize_work_items(&items, thought_ms);
        let fold_hint = Some(compute_step_group_fold_hint(&items));
        let work_ordinal = work_ordinal_counter;
        work_ordinal_counter = work_ordinal_counter.saturating_add(1);
        raw_segments.push(TurnLiveSegmentView::StepGroup {
            key: group_key,
            first_seq,
            items,
            summary,
            thought_duration_ms: thought_ms,
            work_duration_ms,
            started_at_ms,
            latest_activity_ms,
            has_following_content,
            has_running_step,
            work_ordinal,
            fold_hint,
        });
    };

    for (idx, it) in body_items.iter().enumerate() {
        if is_step_row_item(it) {
            step_buf.push(it.clone());
            continue;
        }

        match it {
            TimelineItemView::AssistantMessage {
                seq,
                item_id,
                text,
                streaming,
                ..
            } => {
                if text.trim().is_empty() && !*streaming {
                    continue;
                }
                flush_steps(&mut raw_segments, &mut step_buf, true, Some(it));
                let msg_key = if !item_id.is_empty() {
                    format!("msg-{item_id}")
                } else {
                    format!("msg-seq-{seq}")
                };
                raw_segments.push(TurnLiveSegmentView::AssistantMessage {
                    key: msg_key,
                    item: it.clone(),
                });
            }
            TimelineItemView::AgentMessage { .. } => {
                flush_steps(&mut raw_segments, &mut step_buf, true, Some(it));
                raw_segments.push(TurnLiveSegmentView::AgentMessage {
                    key: stable_timeline_item_key(it),
                    item: it.clone(),
                });
            }
            TimelineItemView::Notice {
                seq,
                level,
                message,
                ..
            } => {
                if level == "wakeup" {
                    flush_steps(&mut raw_segments, &mut step_buf, true, Some(it));
                    raw_segments.push(TurnLiveSegmentView::Wakeup {
                        key: format!("wakeup-{seq}"),
                        label: if message.is_empty() {
                            "Resumed from background task".to_string()
                        } else {
                            message.clone()
                        },
                    });
                } else if is_compaction_notice(level, message) {
                    let is_live = is_live_compaction_notice(level, message);
                    if is_live {
                        // Drop superseded in-progress compaction notices whenever a newer
                        // compaction notice (live or completed) already exists later in the turn.
                        let superseded = body_items[idx + 1..].iter().any(|later| {
                            matches!(
                                later,
                                TimelineItemView::Notice {
                                    level: l2,
                                    message: m2,
                                    ..
                                } if is_compaction_notice(l2, m2)
                            )
                        });
                        if !superseded {
                            flush_steps(&mut raw_segments, &mut step_buf, true, Some(it));
                            raw_segments.push(TurnLiveSegmentView::Compaction {
                                key: format!("compact-live-{seq}"),
                                label: if message.is_empty() {
                                    "Compacting context…".to_string()
                                } else {
                                    message.clone()
                                },
                            });
                        }
                    } else {
                        let normalized = normalize_compaction_label(message, is_compaction_command);
                        let is_dup = matches!(
                            raw_segments.last(),
                            Some(TurnLiveSegmentView::Compaction { label, .. }) if *label == normalized
                        );
                        if !is_dup {
                            flush_steps(&mut raw_segments, &mut step_buf, true, Some(it));
                            raw_segments.push(TurnLiveSegmentView::Compaction {
                                key: format!("compact-{seq}"),
                                label: normalized,
                            });
                        }
                    }
                } else {
                    flush_steps(&mut raw_segments, &mut step_buf, false, Some(it));
                    raw_segments.push(TurnLiveSegmentView::Notice {
                        key: format!("notice-{seq}"),
                        item: it.clone(),
                    });
                }
            }
            _ => {}
        }
    }

    flush_steps(&mut raw_segments, &mut step_buf, false, None);
    raw_segments
}

/// Coalesces contiguous transient API retry notices (`API error (attempt 1..N): ...`) within a
/// turn into a single `TimelineItemView::Notice` anchored at the burst's opening `seq`, so:
/// 1. Streaming retry bursts update ONE banner in place with zero DOM/list key churn,
/// 2. Legacy multi-row retry bursts in existing SQLite histories collapse cleanly into one row,
/// 3. Once forward progress occurs later in the turn, the burst marks `recovered = true` and
///    downgrades `"error"` to `"warning"`, while separate bursts divided by real work stay distinct.
fn coalesce_turn_retry_notices(body_items: &[TimelineItemView]) -> Vec<TimelineItemView> {
    if body_items.is_empty() {
        return Vec::new();
    }

    let mut out = Vec::with_capacity(body_items.len());
    let mut idx = 0;

    while idx < body_items.len() {
        let Some(first) = as_retry_notice_item(&body_items[idx]) else {
            out.push(body_items[idx].clone());
            idx += 1;
            continue;
        };

        let first_seq = first.seq;
        let first_turn_id = first.turn_id.map(ToOwned::to_owned);
        let first_level = first.level;
        let mut max_attempt = first.parsed.attempt;
        let mut max_attempts = first.parsed.max_attempts;
        let mut merged_count = 1u32;
        let mut any_error_level = first_level == "error";
        let mut any_already_recovered = first.parsed.already_recovered;
        let mut latest_detail = first.parsed.detail;
        let mut latest_ts = first.timestamp_ms;
        let mut hidden_between: Vec<TimelineItemView> = Vec::new();

        let mut scan = idx + 1;
        while scan < body_items.len() {
            if matches!(
                &body_items[scan],
                TimelineItemView::AgentMessage {
                    visibility: AgentMessageVisibility::Hidden,
                    ..
                }
            ) {
                hidden_between.push(body_items[scan].clone());
                scan += 1;
                continue;
            }

            if let Some(next) = as_retry_notice_item(&body_items[scan]) {
                merged_count = merged_count.saturating_add(1);
                if next.parsed.attempt >= max_attempt {
                    max_attempt = next.parsed.attempt;
                    if !next.parsed.detail.is_empty() {
                        latest_detail = next.parsed.detail;
                    }
                }
                if next.parsed.max_attempts.is_some() {
                    max_attempts = next.parsed.max_attempts;
                }
                if next.level == "error" {
                    any_error_level = true;
                }
                if next.parsed.already_recovered {
                    any_already_recovered = true;
                }
                if next.timestamp_ms.is_some() {
                    latest_ts = next.timestamp_ms;
                }
                scan += 1;
                continue;
            }

            break;
        }

        let recovered = any_already_recovered || has_subsequent_turn_progress(&body_items[scan..]);
        let effective_level = if recovered {
            "warning".to_string()
        } else if any_error_level {
            "error".to_string()
        } else {
            first_level.to_string()
        };
        let message = orbit_protocol::format_api_retry_notice_message(
            max_attempt,
            max_attempts,
            merged_count,
            recovered,
            &latest_detail,
        );
        let retry = Some(orbit_protocol::build_retry_notice_view(
            max_attempt,
            max_attempts,
            merged_count,
            recovered,
            &latest_detail,
        ));

        out.push(TimelineItemView::Notice {
            seq: first_seq,
            turn_id: first_turn_id,
            level: effective_level,
            message,
            retry,
            timestamp_ms: latest_ts,
        });
        out.extend(hidden_between);
        idx = scan;
    }

    out
}

struct RetryNoticeRef<'a> {
    seq: u64,
    turn_id: Option<&'a str>,
    level: &'a str,
    timestamp_ms: Option<i64>,
    parsed: orbit_protocol::ParsedApiRetryNotice,
}

fn as_retry_notice_item(item: &TimelineItemView) -> Option<RetryNoticeRef<'_>> {
    match item {
        TimelineItemView::Notice {
            seq,
            turn_id,
            level,
            message,
            timestamp_ms,
            ..
        } if level != "wakeup" && !is_compaction_notice(level, message) => {
            let parsed = orbit_protocol::parse_api_retry_notice(message)?;
            Some(RetryNoticeRef {
                seq: *seq,
                turn_id: turn_id.as_deref(),
                level: level.as_str(),
                timestamp_ms: *timestamp_ms,
                parsed,
            })
        }
        _ => None,
    }
}

fn has_subsequent_turn_progress(tail: &[TimelineItemView]) -> bool {
    for item in tail {
        match item {
            TimelineItemView::AssistantThinking { .. }
            | TimelineItemView::ToolCall { .. }
            | TimelineItemView::PermissionRequest { .. }
            | TimelineItemView::QuestionRequest { .. }
            | TimelineItemView::UserPrompt { .. } => return true,
            TimelineItemView::AssistantMessage {
                text, streaming, ..
            } => {
                if *streaming || !text.trim().is_empty() {
                    return true;
                }
            }
            TimelineItemView::AgentMessage { visibility, .. } => {
                if *visibility != AgentMessageVisibility::Hidden {
                    return true;
                }
            }
            TimelineItemView::Notice { level, message, .. } => {
                if level == "wakeup" || is_compaction_notice(level, message) {
                    return true;
                }
                if level == "error" {
                    return false;
                }
            }
        }
    }
    false
}

fn is_compaction_notice(level: &str, message: &str) -> bool {
    level == "compaction"
        || level == "compaction_live"
        || (level != "error" && contains_ascii_case_insensitive(message, "compact"))
}

fn is_live_compaction_notice(level: &str, message: &str) -> bool {
    level == "compaction_live"
        || contains_ascii_case_insensitive(message, "compacting")
        || contains_ascii_case_insensitive(message, "compaction requested")
}

/// Normalize provider compaction notice labels when the turn was explicitly triggered by a
/// manual `/compact` command. Some providers (e.g. Antigravity `CHECKPOINT`) emit the same
/// checkpoint event for manual and automatic compactions; rewriting the auto prefix here also
/// fixes already-persisted timeline history across all clients.
fn normalize_compaction_label(message: &str, is_compaction_command: bool) -> String {
    if !is_compaction_command {
        return message.to_string();
    }
    const AUTO_PREFIX: &str = "Context compacted automatically";
    let trimmed = message.trim();
    if let Some(prefix) = trimmed.get(..AUTO_PREFIX.len())
        && prefix.eq_ignore_ascii_case(AUTO_PREFIX)
    {
        let rest = &trimmed[AUTO_PREFIX.len()..];
        if rest.is_empty() || rest.starts_with(' ') || rest.starts_with('(') {
            return format!("Context compacted{rest}");
        }
    }
    message.to_string()
}

fn compute_thought_duration_ms(
    items: &[TimelineItemView],
    following_item: Option<&TimelineItemView>,
) -> Option<i64> {
    let (first_idx, start_ts) = items.iter().enumerate().find_map(|(idx, it)| {
        if matches!(it, TimelineItemView::AssistantThinking { .. }) {
            timeline_item_timestamp_ms(it).map(|ts| (idx, ts))
        } else {
            None
        }
    })?;

    let end_ts = items[first_idx + 1..]
        .iter()
        .find(|it| !matches!(it, TimelineItemView::AssistantThinking { .. }))
        .and_then(timeline_item_timestamp_ms)
        .or_else(|| {
            following_item
                .filter(|it| !matches!(it, TimelineItemView::AssistantThinking { .. }))
                .and_then(timeline_item_timestamp_ms)
        })?;

    let delta = end_ts - start_ts;
    if delta >= 1000 { Some(delta) } else { None }
}

fn is_step_row_item(item: &TimelineItemView) -> bool {
    matches!(
        item,
        TimelineItemView::AssistantThinking { .. }
            | TimelineItemView::ToolCall { .. }
            | TimelineItemView::PermissionRequest { .. }
            | TimelineItemView::QuestionRequest { .. }
    )
}

fn summarize_single_tool_call(
    status: ToolCallStatus,
    summary_title: &str,
    detail: &ToolCallDetail,
) -> (String, bool) {
    if status == ToolCallStatus::Denied {
        let lbl = if matches!(detail, ToolCallDetail::Shell { .. }) {
            "Stopped running the command"
        } else {
            "You declined"
        };
        return (lbl.to_string(), true);
    }

    let failed = status == ToolCallStatus::Failed;
    let with_failed = |base: String| -> (String, bool) {
        if failed {
            (format!("{base} (failed)"), true)
        } else {
            (base, false)
        }
    };

    match detail {
        ToolCallDetail::FileRead { path, .. } => {
            let name = basename_of_path(path);
            with_failed(if !name.is_empty() {
                format!("Read {name}")
            } else {
                "Read a file".to_string()
            })
        }
        ToolCallDetail::FileEdit { path, .. } => {
            let is_create = is_file_create_detail(summary_title, detail);
            let name = basename_of_path(path);
            let prefix = if is_create { "Created" } else { "Edited" };
            with_failed(if !name.is_empty() {
                format!("{prefix} {name}")
            } else {
                format!("{prefix} a file")
            })
        }
        ToolCallDetail::Search { query, .. } => match classify_search_tool(query, summary_title) {
            SearchSubkind::Web => {
                if failed {
                    ("Failed to search the web".to_string(), true)
                } else {
                    ("Searched the web".to_string(), false)
                }
            }
            SearchSubkind::Glob => with_failed("Looked for files".to_string()),
            SearchSubkind::Grep => with_failed("Searched files".to_string()),
        },
        ToolCallDetail::Shell { .. } => {
            if failed {
                ("Command failed".to_string(), true)
            } else {
                ("Ran a command".to_string(), false)
            }
        }
        ToolCallDetail::Subagent { .. } => with_failed("Ran an agent".to_string()),
        ToolCallDetail::Generic { tool_name, .. } => {
            if PlanTool::named(tool_name).is_some() {
                return (plan_action_label(status).to_owned(), failed);
            }
            let parsed = parse_generic_tool_name(tool_name);
            if let Some(server) = parsed.server_name {
                with_failed(format!("Used {server} integration"))
            } else if !parsed.display_label.is_empty() && parsed.display_label != "Tool" {
                with_failed(format!("Used {}", parsed.display_label))
            } else if failed {
                ("Failed".to_string(), true)
            } else {
                ("Used a tool".to_string(), false)
            }
        }
    }
}

fn build_live_step_status(item: Option<&TimelineItemView>) -> (String, Option<String>) {
    let Some(item) = item else {
        return ("Working…".to_string(), None);
    };
    match item {
        TimelineItemView::AssistantThinking { .. } => ("Thinking…".to_string(), None),
        TimelineItemView::ToolCall {
            summary_title,
            detail,
            status,
            ..
        } => match detail {
            ToolCallDetail::FileRead { path, .. } => {
                let name = basename_of_path(path);
                let label = if !name.is_empty() {
                    format!("Reading {name}…")
                } else {
                    "Reading a file…".to_string()
                };
                (label, None)
            }
            ToolCallDetail::FileEdit { path, .. } => {
                let is_create = is_file_create_detail(summary_title, detail);
                let name = basename_of_path(path);
                let verb = if is_create { "Creating" } else { "Editing" };
                let label = if !name.is_empty() {
                    format!("{verb} {name}…")
                } else {
                    format!("{verb} a file…")
                };
                (label, None)
            }
            ToolCallDetail::Search { query, .. } => {
                match classify_search_tool(query, summary_title) {
                    SearchSubkind::Web => ("Searching the web…".to_string(), None),
                    SearchSubkind::Glob => ("Looking for files…".to_string(), None),
                    SearchSubkind::Grep => {
                        let q = query.split_whitespace().collect::<Vec<_>>().join(" ");
                        let char_len = q.chars().count();
                        let label = if (1..=28).contains(&char_len) {
                            format!("Searching \"{q}\"…")
                        } else {
                            "Searching files…".to_string()
                        };
                        (label, None)
                    }
                }
            }
            ToolCallDetail::Shell { command, .. } => {
                let first_line = command
                    .lines()
                    .map(|ln| ln.split_whitespace().collect::<Vec<_>>().join(" "))
                    .find(|ln| !ln.is_empty())
                    .unwrap_or_default();
                let label = if first_line.is_empty() {
                    "Running a command…".to_string()
                } else {
                    let short_cmd = truncate_chars_head(&first_line, 36).trim_end().to_string();
                    if short_cmd.ends_with('…') {
                        format!("Running {short_cmd}")
                    } else {
                        format!("Running {short_cmd}…")
                    }
                };
                (label, None)
            }
            ToolCallDetail::Subagent { role, .. } => {
                let clean_role = role.split_whitespace().collect::<Vec<_>>().join(" ");
                let char_len = clean_role.chars().count();
                let label = if (1..=28).contains(&char_len) {
                    format!("Running {clean_role}…")
                } else {
                    "Running subagent…".to_string()
                };
                (label, None)
            }
            ToolCallDetail::Generic { tool_name, .. } => {
                if PlanTool::named(tool_name).is_some() {
                    return (plan_action_label(*status).to_owned(), None);
                }
                let parsed = parse_generic_tool_name(tool_name);
                let label = if let Some(server) = parsed.server_name {
                    format!("Using {server}…")
                } else if !parsed.display_label.is_empty() {
                    format!("Using {}…", parsed.display_label)
                } else {
                    "Using a tool…".to_string()
                };
                (label, None)
            }
        },
        _ => ("Working…".to_string(), None),
    }
}

fn truncate_chars_head(s: &str, max_chars: usize) -> String {
    let mut chars = s.chars();
    let collected: String = chars.by_ref().take(max_chars).collect();
    collected
}

fn truncate_chars_tail(s: &str, max_chars: usize) -> String {
    let total = s.chars().count();
    if total <= max_chars {
        return s.to_string();
    }
    s.chars().skip(total - max_chars).collect()
}

fn normalize_detected_url(raw: &str) -> String {
    let replaced = raw.replace("0.0.0.0", "localhost");
    replaced
        .trim_end_matches(&['.', ',', ';', ':', '!', '?'][..])
        .to_string()
}

fn collect_local_urls(text: &str, out: &mut Vec<String>) {
    if text.is_empty() || out.len() >= 8 {
        return;
    }
    let lower = text.to_ascii_lowercase();
    let bytes = text.as_bytes();
    let mut offset = 0;

    while offset < lower.len() && out.len() < 8 {
        let rel_http = lower[offset..].find("http://");
        let rel_https = lower[offset..].find("https://");
        let (rel, scheme_len) = match (rel_http, rel_https) {
            (Some(a), Some(b)) => {
                if a <= b {
                    (a, 7)
                } else {
                    (b, 8)
                }
            }
            (Some(a), None) => (a, 7),
            (None, Some(b)) => (b, 8),
            (None, None) => break,
        };
        let start = offset + rel;
        let word_boundary = if start == 0 {
            true
        } else {
            text[..start]
                .chars()
                .next_back()
                .is_none_or(|c| !c.is_alphanumeric() && c != '_')
        };
        let after_scheme = start + scheme_len;
        if word_boundary && lower.is_char_boundary(after_scheme) {
            let rest_lower = &lower[after_scheme..];
            let host_len = if rest_lower.starts_with("localhost:") {
                Some("localhost".len())
            } else if rest_lower.starts_with("127.0.0.1:") {
                Some("127.0.0.1".len())
            } else if rest_lower.starts_with("0.0.0.0:") {
                Some("0.0.0.0".len())
            } else if rest_lower.starts_with("[::1]:") {
                Some("[::1]".len())
            } else {
                None
            };

            if let Some(hl) = host_len {
                let port_start = after_scheme + hl + 1;
                let mut port_end = port_start;
                while port_end < bytes.len()
                    && bytes[port_end].is_ascii_digit()
                    && (port_end - port_start) < 5
                {
                    port_end += 1;
                }
                let port_digits = port_end - port_start;
                let port_terminated_by_digit =
                    port_end < bytes.len() && bytes[port_end].is_ascii_digit();
                if (2..=5).contains(&port_digits) && !port_terminated_by_digit {
                    let mut url_end = port_end;
                    if url_end < bytes.len() && bytes[url_end] == b'/' {
                        url_end += 1;
                        while url_end < text.len() {
                            let Some(ch) = text[url_end..].chars().next() else {
                                break;
                            };
                            if ch.is_whitespace()
                                || matches!(ch, '"' | '\'' | '`' | '<' | '>' | ')' | ']')
                            {
                                break;
                            }
                            url_end += ch.len_utf8();
                        }
                    }
                    let cleaned = normalize_detected_url(&text[start..url_end]);
                    if !cleaned.is_empty() {
                        push_unique(out, &cleaned);
                    }
                    offset = url_end;
                    continue;
                }
            }
        }
        offset = after_scheme;
    }
}

fn is_ignored_external_host(host_lower: &str) -> bool {
    if host_lower.is_empty() || !host_lower.contains('.') {
        return true;
    }
    if host_lower.starts_with("127.") {
        return true;
    }
    if matches!(
        host_lower,
        "localhost"
            | "localhost.localdomain"
            | "0.0.0.0"
            | "::1"
            | "[::1]"
            | "example.com"
            | "www.example.com"
            | "example.org"
            | "example.net"
            | "w3.org"
            | "www.w3.org"
            | "json-schema.org"
            | "schemas.microsoft.com"
            | "schemas.android.com"
            | "purl.org"
            | "xmlns.com"
            | "ogp.me"
            | "registry.npmjs.org"
            | "registry.yarnpkg.com"
            | "pypi.org"
            | "files.pythonhosted.org"
            | "static.crates.io"
            | "index.crates.io"
            | "api.github.com"
            | "raw.githubusercontent.com"
            | "objects.githubusercontent.com"
            | "codeload.github.com"
    ) {
        return true;
    }
    host_lower.ends_with(".local") || host_lower.ends_with(".example")
}

fn is_static_asset_url_path(path_lower: &str) -> bool {
    let last_seg = path_lower.rsplit('/').next().unwrap_or("");
    const ASSET_EXTS: &[&str] = &[
        ".git", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".ico", ".bmp", ".avif", ".woff",
        ".woff2", ".ttf", ".eot", ".otf", ".map", ".css", ".js", ".mjs", ".cjs", ".wasm", ".mp4",
        ".mov", ".webm", ".mp3", ".wav", ".zip", ".tar", ".gz", ".tgz", ".dmg", ".pkg", ".exe",
        ".deb", ".rpm",
    ];
    ASSET_EXTS.iter().any(|ext| last_seg.ends_with(ext))
}

/// Strips Markdown fenced code blocks (``` / ~~~) and inline backtick code spans so external
/// link extraction only surfaces URLs genuinely referenced in prose, not code snippets or logs.
fn strip_markdown_code_regions(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut in_fence: Option<char> = None;

    for line in text.split_inclusive('\n') {
        let trimmed = line.trim_start();
        if let Some(fence_ch) = in_fence {
            let closes = if fence_ch == '`' {
                trimmed.starts_with("```")
            } else {
                trimmed.starts_with("~~~")
            };
            if closes {
                in_fence = None;
            }
            out.push('\n');
            continue;
        }
        if trimmed.starts_with("```") {
            in_fence = Some('`');
            out.push('\n');
            continue;
        }
        if trimmed.starts_with("~~~") {
            in_fence = Some('~');
            out.push('\n');
            continue;
        }

        // Strip inline backtick spans on this prose line, preserving spaces/newlines
        let bytes = line.as_bytes();
        let mut i = 0;
        let mut inline_ticks: usize = 0;
        while i < bytes.len() {
            if bytes[i] == b'`' {
                let mut tick_end = i;
                while tick_end < bytes.len() && bytes[tick_end] == b'`' {
                    tick_end += 1;
                }
                let run = tick_end - i;
                if inline_ticks == 0 {
                    inline_ticks = run;
                } else if run == inline_ticks {
                    inline_ticks = 0;
                }
                out.push(' ');
                i = tick_end;
                continue;
            }
            if inline_ticks == 0 {
                let Some(ch) = line[i..].chars().next() else {
                    break;
                };
                out.push(ch);
                i += ch.len_utf8();
            } else {
                let Some(ch) = line[i..].chars().next() else {
                    break;
                };
                if ch == '\n' {
                    out.push('\n');
                    inline_ticks = 0;
                } else {
                    out.push(' ');
                }
                i += ch.len_utf8();
            }
        }
    }
    out
}

fn extract_markdown_link_label(text: &str, url_start: usize) -> Option<String> {
    let bytes = text.as_bytes();
    if url_start < 3
        || bytes.get(url_start - 1) != Some(&b'(')
        || bytes.get(url_start - 2) != Some(&b']')
    {
        return None;
    }
    let close_bracket = url_start - 2;
    let search_floor = close_bracket.saturating_sub(180);
    let mut open_bracket = None;
    let mut idx = close_bracket;
    while idx > search_floor {
        idx -= 1;
        match bytes[idx] {
            b'\n' | b'\r' | b']' => return None,
            b'[' => {
                open_bracket = Some(idx);
                break;
            }
            _ => {}
        }
    }
    let open = open_bracket?;
    // Ignore Markdown images `![alt](url)`
    if open > 0 && bytes.get(open - 1) == Some(&b'!') {
        return None;
    }
    let raw_label = text.get(open + 1..close_bracket)?;
    let cleaned: String = raw_label
        .trim()
        .trim_matches(|c: char| matches!(c, '`' | '*' | '_' | '"' | '\''))
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    let lower = cleaned.to_ascii_lowercase();
    if cleaned.is_empty()
        || lower.starts_with("http://")
        || lower.starts_with("https://")
        || cleaned.len() <= 1
    {
        return None;
    }
    Some(cleaned)
}

fn parse_pull_request_url(
    scheme: &str,
    authority: &str,
    path_only: &str,
) -> Option<(String, u64, String)> {
    let segs: Vec<&str> = path_only.split('/').filter(|s| !s.is_empty()).collect();
    if segs.len() < 4 {
        return None;
    }

    // GitLab: /<group...>/<repo>/-/merge_requests/<num>
    if let Some(dash_pos) = segs.iter().position(|s| *s == "-")
        && dash_pos >= 2
        && segs.get(dash_pos + 1).copied() == Some("merge_requests")
        && let Some(num_str) = segs.get(dash_pos + 2)
        && let Ok(number) = num_str.parse::<u64>()
        && number > 0
    {
        let group_repo = segs[..dash_pos].join("/");
        let canonical = format!("{scheme}://{authority}/{group_repo}/-/merge_requests/{number}");
        let repo = if dash_pos >= 2 {
            format!("{}/{}", segs[dash_pos - 2], segs[dash_pos - 1])
        } else {
            group_repo
        };
        return Some((canonical, number, repo));
    }

    // GitHub / GHE (`/owner/repo/pull/123`), Bitbucket (`/ws/repo/pull-requests/123`),
    // Gitea / Forgejo / Codeberg (`/owner/repo/pulls/123`).
    let kind_seg = segs[2];
    if matches!(kind_seg, "pull" | "pull-requests" | "pulls")
        && let Ok(number) = segs[3].parse::<u64>()
        && number > 0
    {
        let owner = segs[0];
        let repo_name = segs[1];
        let canonical = format!("{scheme}://{authority}/{owner}/{repo_name}/{kind_seg}/{number}");
        return Some((canonical, number, format!("{owner}/{repo_name}")));
    }

    None
}

fn is_generic_pr_label(label: &str, number: u64) -> bool {
    let trimmed = label.trim().to_ascii_lowercase();
    trimmed == format!("#{number}")
        || trimmed == format!("pr #{number}")
        || trimmed == format!("pr {number}")
        || trimmed == format!("mr !{number}")
        || trimmed == format!("!{number}")
        || trimmed == format!("pull request #{number}")
}

fn compact_link_fallback_label(display_host: &str, path_and_query: &str) -> String {
    let trimmed_path = path_and_query.trim_end_matches('/');
    if trimmed_path.is_empty() {
        return display_host.to_string();
    }
    let combined = format!("{display_host}{trimmed_path}");
    truncate_chars_head(&combined, 56)
}

fn collect_session_urls_from_text(
    text: &str,
    seq: u64,
    pr_map: &mut HashMap<String, SessionPullRequestView>,
    mut link_map: Option<&mut HashMap<String, SessionLinkView>>,
) {
    if text.is_empty() {
        return;
    }
    let lower = text.to_ascii_lowercase();
    let mut offset = 0;

    while offset < lower.len() {
        let rel_http = lower[offset..].find("http://");
        let rel_https = lower[offset..].find("https://");
        let (rel, scheme_len) = match (rel_http, rel_https) {
            (Some(a), Some(b)) => {
                if a <= b {
                    (a, 7)
                } else {
                    (b, 8)
                }
            }
            (Some(a), None) => (a, 7),
            (None, Some(b)) => (b, 8),
            (None, None) => break,
        };
        let start = offset + rel;
        let after_scheme = start + scheme_len;
        let word_boundary = if start == 0 {
            true
        } else {
            text[..start]
                .chars()
                .next_back()
                .is_none_or(|c| !c.is_alphanumeric() && c != '_')
        };
        if !word_boundary || !text.is_char_boundary(after_scheme) {
            offset = after_scheme;
            continue;
        }

        let mut url_end = after_scheme;
        let mut paren_depth: usize = 0;
        while url_end < text.len() {
            let Some(ch) = text[url_end..].chars().next() else {
                break;
            };
            if ch.is_whitespace()
                || matches!(
                    ch,
                    '"' | '\''
                        | '`'
                        | '<'
                        | '>'
                        | ']'
                        | '['
                        | '{'
                        | '}'
                        | '|'
                        | '\\'
                        | '。'
                        | '，'
                        | '；'
                        | '：'
                        | '、'
                        | '）'
                        | '】'
                        | '」'
                        | '』'
                        | '》'
                )
            {
                break;
            }
            if ch == '(' {
                paren_depth += 1;
            } else if ch == ')' {
                if paren_depth == 0 {
                    break;
                }
                paren_depth -= 1;
            }
            url_end += ch.len_utf8();
        }

        let raw_url = text[start..url_end].trim_end_matches(&['.', ',', ';', ':', '!', '?'][..]);
        offset = url_end.max(after_scheme);

        if raw_url.len() <= scheme_len
            || raw_url.contains('$')
            || raw_url.contains('*')
            || raw_url.contains("...")
        {
            continue;
        }

        let scheme = if scheme_len == 8 { "https" } else { "http" };
        let after = &raw_url[scheme_len..];
        let auth_end = after.find(&['/', '?', '#'][..]).unwrap_or(after.len());
        let authority = &after[..auth_end];
        if authority.is_empty() || authority.contains('@') {
            continue;
        }
        let host_part = if authority.starts_with('[') {
            authority
                .find(']')
                .map(|end| &authority[..=end])
                .unwrap_or(authority)
        } else {
            authority.split(':').next().unwrap_or(authority)
        };
        let host_lower = host_part.to_ascii_lowercase();
        if is_ignored_external_host(&host_lower) {
            continue;
        }

        let rest = &after[auth_end..];
        let path_end = rest.find(&['?', '#'][..]).unwrap_or(rest.len());
        let path_only = &rest[..path_end];
        let md_label = extract_markdown_link_label(text, start);

        if let Some((canonical_url, number, repo)) =
            parse_pull_request_url(scheme, authority, path_only)
        {
            let title = md_label
                .as_deref()
                .filter(|lbl| !is_generic_pr_label(lbl, number))
                .map(|lbl| truncate_chars_head(lbl, 72));
            let key = canonical_url.to_ascii_lowercase();
            pr_map
                .entry(key)
                .and_modify(|prev| {
                    prev.last_seq = prev.last_seq.max(seq);
                    if prev.title.is_none() && title.is_some() {
                        prev.title = title.clone();
                    }
                })
                .or_insert_with(|| SessionPullRequestView {
                    url: canonical_url,
                    number,
                    repo,
                    title,
                    last_seq: seq,
                });
            continue;
        }

        let Some(links) = link_map.as_deref_mut() else {
            continue;
        };

        if is_static_asset_url_path(&path_only.to_ascii_lowercase()) {
            continue;
        }

        let display_host = host_lower.strip_prefix("www.").unwrap_or(&host_lower);
        let canonical_url = if rest == "/" {
            raw_url[..raw_url.len() - 1].to_string()
        } else {
            raw_url.to_string()
        };
        let fallback_label = compact_link_fallback_label(display_host, path_only);
        let has_md_label = md_label.is_some();
        let label = md_label
            .map(|lbl| truncate_chars_head(&lbl, 64))
            .unwrap_or_else(|| fallback_label.clone());
        let key = canonical_url.to_ascii_lowercase();
        links
            .entry(key)
            .and_modify(|prev| {
                prev.last_seq = prev.last_seq.max(seq);
                if has_md_label && prev.label == fallback_label {
                    prev.label = label.clone();
                }
            })
            .or_insert_with(|| SessionLinkView {
                url: canonical_url,
                label,
                host: display_host.to_string(),
                last_seq: seq,
            });
    }
}

fn collect_prose_urls(
    text: &str,
    seq: u64,
    pr_map: &mut HashMap<String, SessionPullRequestView>,
    link_map: &mut HashMap<String, SessionLinkView>,
) {
    if text.is_empty() {
        return;
    }
    let prose = strip_markdown_code_regions(text);
    collect_session_urls_from_text(&prose, seq, pr_map, Some(link_map));
    // Also scan full raw text for PR URLs alone in case a PR URL was pasted inside inline backticks.
    collect_session_urls_from_text(text, seq, pr_map, None);
}

fn extract_legacy_log_path_from_line(line: &str) -> Option<String> {
    for marker in ["Task logs are available at: file://", "Log: file://"] {
        if let Some(idx) = line.find(marker) {
            let rest = &line[idx + marker.len()..];
            let path = rest
                .split(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | ')'))
                .next()
                .unwrap_or("")
                .trim_end_matches('.');
            if !path.is_empty() {
                return Some(path.to_string());
            }
        }
    }
    None
}

/// Strict header-anchored fallback parser for legacy persisted timelines written before structured
/// `BackgroundTaskInfo` existed.
///
/// Only recognizes authentic Antigravity background-task headers where optional blank lines and
/// `Created At:` metadata lines are immediately followed at column 0 by
/// `Tool is running as a background task with task id: <session>/<task>`. Completed tool outputs
/// (`Completed At:`, `Command exited with code`, `Showing lines `, `Command output:`), source code
/// snippets, and embedded quotes are strictly rejected.
pub(crate) fn parse_legacy_bg_task_metadata(
    output_preview: &str,
) -> Option<(String, Option<String>, Option<String>)> {
    const MARKER: &str = "Tool is running as a background task with task id:";
    let mut lines = output_preview.lines().enumerate();
    let mut marker_rest: Option<&str> = None;
    let mut marker_idx: usize = 0;

    for (idx, raw_line) in lines.by_ref() {
        let line = raw_line.trim_end_matches('\r');
        if line.trim().is_empty() {
            if idx >= 4 {
                return None;
            }
            continue;
        }
        if line.starts_with("Created At:") {
            if idx >= 4 {
                return None;
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix(MARKER) {
            marker_rest = Some(rest);
            marker_idx = idx;
        }
        break;
    }

    let task_id = marker_rest?.trim().trim_end_matches('.');
    let (session_part, task_part) = task_id.split_once('/')?;
    if session_part.is_empty()
        || task_part.is_empty()
        || !task_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '/' | ':' | '.'))
    {
        return None;
    }

    let mut label: Option<String> = None;
    let mut log_path: Option<String> = None;
    for (idx, raw_line) in lines {
        if idx > marker_idx + 10 {
            break;
        }
        let line = raw_line.trim_end_matches('\r');
        if line.starts_with("Log output:") {
            break;
        }
        if label.is_none()
            && let Some(desc) = line.strip_prefix("Task Description:")
        {
            let trimmed = desc.trim();
            if !trimmed.is_empty() {
                label = Some(trimmed.to_string());
            }
        }
        if log_path.is_none()
            && let Some(path) = extract_legacy_log_path_from_line(line)
        {
            log_path = Some(path);
        }
    }

    Some((task_id.to_string(), label, log_path))
}

fn truncate_with_ellipsis(raw: &str, max_chars: usize) -> String {
    let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.chars().count() <= max_chars {
        return collapsed;
    }
    let keep = max_chars.saturating_sub(1);
    let prefix: String = collapsed.chars().take(keep).collect();
    format!("{}…", prefix.trim_end())
}

fn is_env_assignment_token(tok: &str) -> bool {
    let Some((lhs, _)) = tok.split_once('=') else {
        return false;
    };
    !lhs.is_empty()
        && lhs
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
        && lhs.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
}

fn is_shell_like_text(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return false;
    }
    if starts_with_ignore_ascii_case(trimmed, "sleep ")
        || starts_with_ignore_ascii_case(trimmed, "cd ")
        || starts_with_ignore_ascii_case(trimmed, "set -")
        || starts_with_ignore_ascii_case(trimmed, "export ")
        || trimmed.starts_with("/bin/")
        || trimmed.starts_with("/usr/bin/")
        || trimmed.starts_with("./")
        || trimmed.starts_with("$ ")
        || trimmed.contains("&&")
        || trimmed.contains("||")
        || trimmed.contains('|')
        || trimmed.contains("$(")
        || trimmed.contains(';')
    {
        return true;
    }
    let first_tok = trimmed.split_whitespace().next().unwrap_or("");
    if is_env_assignment_token(first_tok) {
        return true;
    }
    matches!(
        first_tok,
        "gh" | "cargo"
            | "npm"
            | "pnpm"
            | "yarn"
            | "bun"
            | "npx"
            | "vitest"
            | "vite"
            | "next"
            | "tsc"
            | "node"
            | "git"
            | "pytest"
            | "python"
            | "python3"
            | "uv"
            | "go"
            | "xcodebuild"
            | "gradle"
            | "gradlew"
            | "docker"
            | "kubectl"
            | "sh"
            | "bash"
            | "zsh"
            | "env"
            | "nohup"
            | "timeout"
            | "caffeinate"
    )
}

fn format_timer_duration_short(total_seconds: u64) -> String {
    let secs = total_seconds.max(1);
    if secs < 60 {
        return format!("{secs}s");
    }
    let minutes = secs / 60;
    let rem_secs = secs % 60;
    if minutes >= 60 {
        let hours = minutes / 60;
        let rem_min = minutes % 60;
        return if rem_min > 0 {
            format!("{hours}h {rem_min}m")
        } else {
            format!("{hours}h")
        };
    }
    if rem_secs > 0 {
        format!("{minutes}m {rem_secs}s")
    } else {
        format!("{minutes}m")
    }
}

fn extract_timer_bg_details(
    detail: &ToolCallDetail,
    clean_label: Option<&str>,
) -> (Option<String>, Option<String>, Option<String>) {
    let mut fallback_title: Option<String> = None;
    let mut subtitle_parts: Vec<String> = Vec::new();
    let mut prompt_preview: Option<String> = None;

    if let ToolCallDetail::Generic { arguments_json, .. } = detail
        && let Ok(serde_json::Value::Object(map)) =
            serde_json::from_str::<serde_json::Value>(arguments_json)
    {
        let duration_secs = map
            .get("duration_seconds")
            .or_else(|| map.get("DurationSeconds"))
            .and_then(serde_json::Value::as_f64)
            .filter(|v| v.is_finite() && *v > 0.0)
            .map(|v| v.round() as u64);
        let cron = map
            .get("cron_expression")
            .or_else(|| map.get("CronExpression"))
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let condition = map
            .get("timer_condition")
            .or_else(|| map.get("TimerCondition"))
            .or_else(|| map.get("condition"))
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("never"));
        let prompt = map
            .get("prompt")
            .or_else(|| map.get("Prompt"))
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty());

        if let Some(c) = cron {
            fallback_title = Some(truncate_with_ellipsis(&format!("Scheduled · {c}"), 48));
            subtitle_parts.push(c.to_string());
        } else if let Some(secs) = duration_secs {
            let dur = format_timer_duration_short(secs);
            fallback_title = Some(format!("Timer · {dur}"));
            subtitle_parts.push(dur);
        }
        if let Some(cond) = condition {
            subtitle_parts.push(cond.to_string());
        }
        if let Some(p) = prompt {
            prompt_preview = Some(p.to_string());
        }
    }

    if prompt_preview.is_none()
        && let Some(lbl) = clean_label
        && let Some((_, tail)) = lbl.split_once(',')
        && let Some(p) = tail
            .trim()
            .strip_prefix("Prompt:")
            .or_else(|| tail.trim().strip_prefix("prompt:"))
            .map(str::trim)
            .filter(|p| !p.is_empty())
    {
        prompt_preview = Some(p.to_string());
    }

    let subtitle = (!subtitle_parts.is_empty()).then(|| subtitle_parts.join(" · "));
    (fallback_title, subtitle, prompt_preview)
}

fn format_timer_or_cron_label(label: &str) -> Option<String> {
    let trimmed = label.trim();
    if let Some(rest) = trimmed
        .strip_prefix("Timer:")
        .or_else(|| trimmed.strip_prefix("timer:"))
    {
        let rest = rest.trim();
        let (dur_part, prompt_part) = match rest.split_once(',') {
            Some((d, tail)) => {
                let prompt = tail
                    .trim()
                    .strip_prefix("Prompt:")
                    .or_else(|| tail.trim().strip_prefix("prompt:"))
                    .map(str::trim)
                    .filter(|p| !p.is_empty());
                (d.trim(), prompt)
            }
            None => (rest, None),
        };
        if dur_part.is_empty() {
            return Some("Timer".to_string());
        }
        if let Some(p) = prompt_part {
            let first_line = p
                .lines()
                .map(str::trim)
                .find(|l| !l.is_empty())
                .unwrap_or("");
            let collapsed = first_line.split_whitespace().collect::<Vec<_>>().join(" ");
            if !collapsed.is_empty() && collapsed.chars().count() <= 24 {
                return Some(truncate_with_ellipsis(
                    &format!("Timer · {dur_part} · {collapsed}"),
                    48,
                ));
            }
        }
        return Some(truncate_with_ellipsis(&format!("Timer · {dur_part}"), 48));
    }
    if starts_with_ignore_ascii_case(trimmed, "cron:") {
        return Some("Scheduled task".to_string());
    }
    None
}

fn split_shell_chain_segments(raw: &str) -> Vec<String> {
    let mut segments = Vec::new();
    let mut current = String::new();
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    let mut chars = raw.chars().peekable();

    while let Some(ch) = chars.next() {
        if escaped {
            current.push(ch);
            escaped = false;
            continue;
        }
        if ch == '\\' && !in_single {
            current.push(ch);
            escaped = true;
            continue;
        }
        if ch == '\'' && !in_double {
            in_single = !in_single;
            current.push(ch);
            continue;
        }
        if ch == '"' && !in_single {
            in_double = !in_double;
            current.push(ch);
            continue;
        }
        if !in_single && !in_double {
            if ch == '\n' || ch == ';' {
                let trimmed = current.trim();
                if !trimmed.is_empty() && !trimmed.starts_with('#') {
                    segments.push(trimmed.to_string());
                }
                current.clear();
                continue;
            }
            if ch == '&' && chars.peek() == Some(&'&') {
                let _ = chars.next();
                let trimmed = current.trim();
                if !trimmed.is_empty() && !trimmed.starts_with('#') {
                    segments.push(trimmed.to_string());
                }
                current.clear();
                continue;
            }
        }
        current.push(ch);
    }

    let trimmed = current.trim();
    if !trimmed.is_empty() && !trimmed.starts_with('#') {
        segments.push(trimmed.to_string());
    }
    segments
}

fn strip_unquoted_pipe_and_redirects(seg: &str) -> String {
    let mut out = String::with_capacity(seg.len());
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    let mut hit_redirect = false;

    for ch in seg.chars() {
        if escaped {
            out.push(ch);
            escaped = false;
            continue;
        }
        if ch == '\\' && !in_single {
            out.push(ch);
            escaped = true;
            continue;
        }
        if ch == '\'' && !in_double {
            in_single = !in_single;
            out.push(ch);
            continue;
        }
        if ch == '"' && !in_single {
            in_double = !in_double;
            out.push(ch);
            continue;
        }
        if !in_single && !in_double {
            if ch == '|' {
                break;
            }
            if ch == '>' {
                hit_redirect = true;
                break;
            }
        }
        out.push(ch);
    }

    if hit_redirect {
        let trimmed = out.trim_end();
        let cleaned = trimmed
            .strip_suffix('&')
            .or_else(|| {
                let last = trimmed.chars().next_back()?;
                if !last.is_ascii_digit() {
                    return None;
                }
                let before = &trimmed[..trimmed.len() - last.len_utf8()];
                if before.is_empty() || before.chars().next_back().is_some_and(char::is_whitespace)
                {
                    Some(before)
                } else {
                    None
                }
            })
            .unwrap_or(trimmed);
        cleaned.trim().to_string()
    } else {
        out.trim().to_string()
    }
}

fn unwrap_shell_dash_c(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    let mut parts = trimmed.splitn(3, char::is_whitespace);
    let bin = parts.next()?;
    let bin_name = bin.rsplit('/').next().unwrap_or(bin);
    if !matches!(bin_name, "sh" | "bash" | "zsh") {
        return None;
    }
    let flag = parts.next()?.trim();
    if !matches!(flag, "-c" | "-lc" | "-cl") {
        return None;
    }
    let body = parts.next()?.trim();
    let unwrapped = if (body.starts_with('"') && body.ends_with('"') && body.len() >= 2)
        || (body.starts_with('\'') && body.ends_with('\'') && body.len() >= 2)
    {
        &body[1..body.len() - 1]
    } else {
        body
    };
    (!unwrapped.trim().is_empty()).then(|| unwrapped.trim().to_string())
}

fn strip_leading_env_and_wrappers(seg: &str) -> String {
    let mut tokens: Vec<&str> = seg
        .trim()
        .trim_start_matches("$ ")
        .split_whitespace()
        .collect();
    let mut idx = 0usize;
    while idx < tokens.len() {
        let tok = tokens[idx];
        if is_env_assignment_token(tok) {
            idx += 1;
            continue;
        }
        if matches!(tok, "env" | "nohup" | "time" | "exec") {
            idx += 1;
            continue;
        }
        if tok == "caffeinate" {
            idx += 1;
            while idx < tokens.len() && tokens[idx].starts_with('-') {
                idx += 1;
            }
            continue;
        }
        if tok == "timeout" {
            idx += 1;
            while idx < tokens.len() && tokens[idx].starts_with('-') {
                idx += 1;
            }
            if idx < tokens.len() {
                idx += 1; // skip duration token
            }
            continue;
        }
        break;
    }
    tokens.drain(..idx);
    tokens.join(" ")
}

fn is_shell_setup_boilerplate(cleaned_seg: &str) -> bool {
    let first = cleaned_seg.split_whitespace().next().unwrap_or("");
    matches!(
        first,
        "cd" | "sleep" | "set" | "export" | "unset" | "ulimit" | "umask" | "true" | ":"
    )
}

fn extract_primary_shell_command(raw: &str) -> String {
    let unwrapped = unwrap_shell_dash_c(raw);
    let source = unwrapped.as_deref().unwrap_or(raw);
    let segments = split_shell_chain_segments(source);
    for seg in &segments {
        let stripped = strip_leading_env_and_wrappers(seg);
        if stripped.is_empty() || is_shell_setup_boilerplate(&stripped) {
            continue;
        }
        return stripped;
    }
    segments
        .last()
        .map(|s| strip_leading_env_and_wrappers(s))
        .unwrap_or_default()
}

fn extract_cargo_package_arg(tokens: &[&str]) -> Option<String> {
    let mut idx = 0usize;
    while idx < tokens.len() {
        let tok = tokens[idx];
        if (tok == "-p" || tok == "--package")
            && let Some(pkg) = tokens.get(idx + 1)
            && !pkg.starts_with('-')
            && !pkg.is_empty()
        {
            return Some((*pkg).to_string());
        }
        if let Some(pkg) = tok.strip_prefix("--package=")
            && !pkg.is_empty()
        {
            return Some(pkg.to_string());
        }
        idx += 1;
    }
    None
}

fn summarize_shell_command(raw_command: &str) -> Option<String> {
    let primary_full = extract_primary_shell_command(raw_command);
    if primary_full.is_empty() {
        return None;
    }
    let primary_cmd = strip_unquoted_pipe_and_redirects(&primary_full);
    let tokens: Vec<&str> = primary_cmd.split_whitespace().collect();
    let first = *tokens.first()?;
    let bin = first.rsplit('/').next().unwrap_or(first);

    match bin {
        "gh" => match (tokens.get(1).copied(), tokens.get(2).copied()) {
            (Some("pr"), Some("checks")) => {
                let is_watch = tokens.iter().any(|t| *t == "--watch" || *t == "-w");
                let pr_num = tokens[3..].iter().find_map(|t| {
                    let clean = t.trim_start_matches('#');
                    (!clean.is_empty() && clean.chars().all(|c| c.is_ascii_digit()))
                        .then_some(clean)
                });
                let verb = if is_watch { "Watch" } else { "Check" };
                return Some(match pr_num {
                    Some(n) => format!("{verb} PR #{n} CI"),
                    None => format!("{verb} PR CI"),
                });
            }
            (Some("run"), Some("watch")) => return Some("Watch GitHub Actions".to_string()),
            (Some("pr"), Some("create")) => return Some("Create pull request".to_string()),
            (Some("pr"), Some("merge")) => return Some("Merge pull request".to_string()),
            _ => {}
        },
        "cargo" => {
            let sub = tokens.get(1).copied().unwrap_or("");
            let sub2 = tokens.get(2).copied().unwrap_or("");
            let pkg = extract_cargo_package_arg(&tokens);
            let with_pkg = |base: &str| match &pkg {
                Some(p) => truncate_with_ellipsis(&format!("{base} ({p})"), 48),
                None => base.to_string(),
            };
            match (sub, sub2) {
                ("tauri", "build") => return Some("Build Desktop app".to_string()),
                ("tauri", "dev") => return Some("Run dev server".to_string()),
                ("test", _) => return Some(with_pkg("Run Rust tests")),
                ("clippy", _) => return Some(with_pkg("Lint Rust")),
                ("build", _) => return Some(with_pkg("Build Rust")),
                ("run", _) => return Some("Run local app".to_string()),
                _ => {}
            }
        }
        "npm" | "pnpm" | "yarn" | "bun" => {
            let sub = tokens.get(1).copied().unwrap_or("");
            let script = if sub == "run" {
                tokens.get(2).copied().unwrap_or("")
            } else {
                sub
            };
            let script_arg = if sub == "run" {
                tokens.get(3).copied().unwrap_or("")
            } else {
                tokens.get(2).copied().unwrap_or("")
            };
            match script {
                "test" | "vitest" => return Some("Run frontend tests".to_string()),
                "tauri" if script_arg == "build" => return Some("Build Desktop app".to_string()),
                "tauri" if script_arg == "dev" => return Some("Run dev server".to_string()),
                "build" => return Some("Build frontend".to_string()),
                "typecheck" | "tsc" => return Some("Typecheck frontend".to_string()),
                "dev" | "start" | "preview" => return Some("Run dev server".to_string()),
                _ => {}
            }
        }
        "npx" => match (tokens.get(1).copied(), tokens.get(2).copied()) {
            (Some("vitest"), _) => return Some("Run frontend tests".to_string()),
            (Some("vite"), Some("build")) => return Some("Build frontend".to_string()),
            (Some("vite"), _) | (Some("next"), Some("dev")) => {
                return Some("Run dev server".to_string());
            }
            (Some("tsc"), _) => return Some("Typecheck frontend".to_string()),
            (Some("tauri"), Some("build")) => return Some("Build Desktop app".to_string()),
            (Some("tauri"), Some("dev")) => return Some("Run dev server".to_string()),
            _ => {}
        },
        "vitest" => return Some("Run frontend tests".to_string()),
        "vite" => {
            if tokens.get(1).copied() == Some("build") {
                return Some("Build frontend".to_string());
            }
            return Some("Run dev server".to_string());
        }
        "next" => {
            if tokens.get(1).copied() == Some("dev") {
                return Some("Run dev server".to_string());
            }
            if tokens.get(1).copied() == Some("build") {
                return Some("Build frontend".to_string());
            }
        }
        "tsc" => return Some("Typecheck frontend".to_string()),
        "node" => {
            if tokens.contains(&"--test") {
                return Some("Run frontend tests".to_string());
            }
        }
        "git" => {
            if matches!(tokens.get(1).copied(), Some("push" | "pull" | "fetch")) {
                return Some("Sync Git remote".to_string());
            }
        }
        "pytest" => return Some("Run Python tests".to_string()),
        "python" | "python3" => {
            if tokens.windows(2).any(|w| w == ["-m", "pytest"]) {
                return Some("Run Python tests".to_string());
            }
            return Some("Run Python script".to_string());
        }
        "uv" => {
            if tokens.contains(&"pytest") {
                return Some("Run Python tests".to_string());
            }
        }
        "go" => match tokens.get(1).copied() {
            Some("test") => return Some("Run Go tests".to_string()),
            Some("build") => return Some("Build Go project".to_string()),
            _ => {}
        },
        "xcodebuild" => return Some("Build iOS / macOS app".to_string()),
        "gradle" | "gradlew" => return Some("Build Android app".to_string()),
        "docker" => return Some("Run container task".to_string()),
        "kubectl" => return Some("Run Kubernetes task".to_string()),
        _ => {}
    }

    Some(truncate_with_ellipsis(&primary_cmd, 44))
}

/// Deterministic, zero-API-quota human-readable title formatter for asynchronous background tasks.
pub fn summarize_background_task_title(
    label: Option<&str>,
    command: Option<&str>,
    summary_title: &str,
) -> String {
    let clean_label = label.map(str::trim).filter(|s| !s.is_empty());

    if let Some(lbl) = clean_label
        && !is_shell_like_text(lbl)
    {
        if let Some(formatted) = format_timer_or_cron_label(lbl) {
            return formatted;
        }
        return truncate_with_ellipsis(lbl, 48);
    }

    if let Some(cmd) = command.map(str::trim).filter(|s| !s.is_empty())
        && let Some(summarized) = summarize_shell_command(cmd)
    {
        return summarized;
    }

    if let Some(lbl) = clean_label
        && let Some(summarized) = summarize_shell_command(lbl)
    {
        return summarized;
    }

    let clean_summary = summary_title.trim();
    if !clean_summary.is_empty()
        && !clean_summary.eq_ignore_ascii_case("run shell")
        && !clean_summary.eq_ignore_ascii_case("shell")
    {
        if is_shell_like_text(clean_summary)
            && let Some(summarized) = summarize_shell_command(clean_summary)
        {
            return summarized;
        }
        return truncate_with_ellipsis(clean_summary, 48);
    }

    "Background task".to_string()
}

fn is_generic_subagent_role(role: &str) -> bool {
    let trimmed = role.trim();
    trimmed.is_empty() || trimmed.eq_ignore_ascii_case("subagent")
}

fn derive_subagent_title_from_prompt(prompt: &str) -> Option<String> {
    let first_line = prompt.lines().map(str::trim).find(|l| !l.is_empty())?;
    let cleaned = strip_markdown_line_prefix(first_line);
    let collapsed = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return None;
    }
    Some(truncate_with_ellipsis(&collapsed, 36))
}

fn resolve_subagent_display_role(raw_role: &str, prompt_or_subtitle: Option<&str>) -> String {
    let trimmed = raw_role.trim();
    if !is_generic_subagent_role(trimmed) {
        return trimmed.to_string();
    }
    if let Some(derived) = prompt_or_subtitle.and_then(derive_subagent_title_from_prompt) {
        return derived;
    }
    "Subagent".to_string()
}

#[derive(Clone, Copy)]
enum PlanTool {
    UpdateSteps,
    UpdatePlan,
    TodoWrite,
    TaskCreate,
    TaskUpdate,
}

fn plan_action_label(status: ToolCallStatus) -> &'static str {
    match status {
        ToolCallStatus::Running => "Updating plan…",
        ToolCallStatus::Completed => "Updated plan",
        ToolCallStatus::Failed => "Plan update failed",
        ToolCallStatus::Denied => "Declined plan update",
    }
}

impl PlanTool {
    fn named(name: &str) -> Option<Self> {
        let lower = name.trim().to_ascii_lowercase();
        // Codex uses "server/tool", while Claude and ACP also expose MCP tool names.
        let mut name = lower
            .split_once('/')
            .map_or(lower.as_str(), |(_, tool)| tool);
        loop {
            if let Some(inner) = name
                .strip_prefix("run ")
                .or_else(|| name.strip_prefix("default_api:"))
            {
                name = inner.trim_start();
            } else if let Some(inner) = name.strip_prefix("mcp__") {
                name = inner.rsplit("__").next().unwrap_or(inner).trim_start();
            } else {
                break;
            }
        }
        match name {
            "update_steps" => Some(Self::UpdateSteps),
            "update_plan" => Some(Self::UpdatePlan),
            "todowrite" | "todo_write" => Some(Self::TodoWrite),
            "taskcreate" | "task_create" => Some(Self::TaskCreate),
            "taskupdate" | "task_update" => Some(Self::TaskUpdate),
            _ => None,
        }
    }
}

impl SessionPlanStepStatus {
    fn from_provider(value: &str) -> Self {
        match value.trim() {
            "done" | "completed" => Self::Completed,
            "in_progress" | "inProgress" | "running" => Self::InProgress,
            "skipped" | "cancelled" | "canceled" => Self::Skipped,
            "failed" | "error" => Self::Failed,
            _ => Self::Pending,
        }
    }
}

#[derive(Default)]
struct SessionPlan {
    steps: Vec<SessionPlanStepView>,
    new_turn: bool,
    has_settled_assistant: bool,
    // Native Claude task numbers span turns and are not reused after deletion.
    last_task_number: u64,
    create_calls: HashSet<String>,
}

fn plan_text(value: &serde_json::Value) -> Option<&str> {
    value.as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn created_task_id(preview: &serde_json::Value) -> Option<String> {
    // Some captured tool envelopes retain the structured result or its text preview.
    // Current Claude Generic events normally retain only the tool input.
    let decoded;
    let result = if let Some(text) = preview.as_str() {
        if let Some((id, rest)) = text
            .trim()
            .strip_prefix("Task #")
            .and_then(|rest| rest.split_once(' '))
            && rest.starts_with("created")
            && !id.is_empty()
        {
            return Some(id.to_owned());
        }
        decoded = serde_json::from_str(text).ok()?;
        &decoded
    } else {
        preview
    };
    result
        .pointer("/task/id")
        .and_then(plan_text)
        .map(str::to_owned)
}

impl SessionPlan {
    fn observe(&mut self, item: &TimelineItemView, has_open_turn: bool) {
        if starts_stage_turn(item, has_open_turn, self.has_settled_assistant) {
            self.new_turn = true;
            self.has_settled_assistant = false;
            self.create_calls.clear();
            return;
        }
        if matches!(
            item,
            TimelineItemView::AssistantMessage {
                streaming: false,
                ..
            }
        ) {
            self.has_settled_assistant = true;
        }
        match item {
            TimelineItemView::ToolCall {
                seq,
                call_id,
                status: ToolCallStatus::Running | ToolCallStatus::Completed,
                detail:
                    ToolCallDetail::Generic {
                        tool_name,
                        arguments_json,
                    },
                ..
            } => {
                if let Some(tool) = PlanTool::named(tool_name)
                    && let Ok(args) = serde_json::from_str(arguments_json)
                {
                    self.apply_tool(tool, &args, call_id, *seq);
                }
            }
            TimelineItemView::Notice { seq, message, .. } => {
                if let Some(rows) = acp_plan_steps(message, *seq) {
                    self.replace_snapshot(rows);
                }
            }
            _ => {}
        }
    }

    fn apply_tool(&mut self, tool: PlanTool, args: &serde_json::Value, call_id: &str, seq: u64) {
        let (list_key, title_key) = match tool {
            PlanTool::UpdateSteps => ("steps", "title"),
            PlanTool::UpdatePlan => ("plan", "step"),
            PlanTool::TodoWrite => ("todos", "content"),
            PlanTool::TaskCreate => return self.create_task(args, call_id, seq),
            PlanTool::TaskUpdate => return self.update_task(args, seq),
        };
        if let Some(entries) = args[list_key].as_array() {
            let rows = entries
                .iter()
                .map(|row| {
                    Some(SessionPlanStepView {
                        id: plan_text(&row["id"]).unwrap_or_default().to_owned(),
                        title: plan_text(&row[title_key])?.to_owned(),
                        status: SessionPlanStepStatus::from_provider(
                            row["status"].as_str().unwrap_or_default(),
                        ),
                        active_form: plan_text(&row["activeForm"]).map(str::to_owned),
                        updated_seq: seq,
                    })
                })
                .collect::<Option<Vec<_>>>();
            if let Some(rows) = rows {
                self.replace_snapshot(rows);
            }
        }
    }

    fn create_task(&mut self, args: &serde_json::Value, call_id: &str, seq: u64) {
        let Some(title) = plan_text(&args["subject"]) else {
            return;
        };
        if !call_id.is_empty() && !self.create_calls.insert(call_id.to_owned()) {
            return;
        }
        if self.new_turn {
            self.steps.clear();
            self.new_turn = false;
        }
        let id = created_task_id(&args["output_preview"]).unwrap_or_else(|| {
            loop {
                let Some(next) = self.last_task_number.checked_add(1) else {
                    return call_id.to_owned();
                };
                self.last_task_number = next;
                let id = next.to_string();
                if !self.steps.iter().any(|step| step.id == id) {
                    return id;
                }
            }
        });
        if let Ok(number) = id.parse::<u64>() {
            self.last_task_number = self.last_task_number.max(number);
        }
        if !self.steps.iter().any(|step| step.id == id) {
            self.steps.push(SessionPlanStepView {
                id,
                title: title.to_owned(),
                active_form: plan_text(&args["activeForm"]).map(str::to_owned),
                status: SessionPlanStepStatus::Pending,
                updated_seq: seq,
            });
        }
    }

    fn update_task(&mut self, args: &serde_json::Value, seq: u64) {
        let Some(id) = plan_text(&args["taskId"]) else {
            return;
        };
        let Some(index) = self.steps.iter().position(|step| step.id == id) else {
            return;
        };
        let status = plan_text(&args["status"]);
        if status == Some("deleted") {
            self.steps.remove(index);
            return;
        }
        let step = &mut self.steps[index];
        let subject = plan_text(&args["subject"]);
        let active_form = args["activeForm"].as_str();
        if status.is_none() && subject.is_none() && active_form.is_none() {
            return;
        }
        if let Some(status) = status {
            step.status = SessionPlanStepStatus::from_provider(status);
        }
        if let Some(title) = subject {
            step.title = title.to_owned();
        }
        if active_form.is_some() {
            step.active_form = plan_text(&args["activeForm"]).map(str::to_owned);
        }
        step.updated_seq = seq;
    }

    fn replace_snapshot(&mut self, mut steps: Vec<SessionPlanStepView>) {
        // Snapshot tools without IDs can reorder their steps. Match by title and
        // occurrence within this turn, allocating compact IDs only for new rows.
        let mut previous = HashMap::<&str, Vec<&String>>::new();
        if !self.new_turn {
            for step in self.steps.iter().rev() {
                previous.entry(&step.title).or_default().push(&step.id);
            }
        }
        let mut ids = HashSet::new();
        for (index, step) in steps.iter_mut().enumerate() {
            if step.id.is_empty() {
                step.id = previous
                    .get_mut(step.title.as_str())
                    .and_then(Vec::pop)
                    .cloned()
                    .unwrap_or_else(|| format!("plan-{}-{index}", step.updated_seq));
            }
            if !ids.insert(step.id.as_str()) {
                return;
            }
        }
        self.steps = steps;
        self.new_turn = false;
    }
}

fn acp_plan_steps(message: &str, seq: u64) -> Option<Vec<SessionPlanStepView>> {
    let mut steps: Vec<SessionPlanStepView> = Vec::new();
    for line in message.strip_prefix("Plan:\n")?.lines() {
        let entry = line.split_once("] ").and_then(|(marker, title)| {
            let status = match marker {
                "[x" => SessionPlanStepStatus::Completed,
                "[~" => SessionPlanStepStatus::InProgress,
                "[ " => SessionPlanStepStatus::Pending,
                "[-" => SessionPlanStepStatus::Skipped,
                "[!" => SessionPlanStepStatus::Failed,
                _ => return None,
            };
            Some((status, title.trim()))
        });
        if let Some((status, title)) = entry {
            if title.is_empty() {
                return None;
            }
            steps.push(SessionPlanStepView {
                id: String::new(),
                title: title.to_owned(),
                status,
                active_form: None,
                updated_seq: seq,
            });
        } else {
            // ACP content can span lines. The adapters prefix only the first line.
            let step = steps.last_mut()?;
            step.title.push('\n');
            step.title.push_str(line);
        }
    }
    Some(steps)
}

/// Derive compact, deduplicated session inventory (touched files, genuinely asynchronous active
/// background tasks, subagents, and detected localhost preview URLs) from the active timeline &
/// host state.
pub fn derive_session_insights(
    items: &[TimelineItemView],
    cwd: Option<&str>,
    current_agent: Option<&AgentCardView>,
    host_agents: &[AgentCardView],
    provider_subagents: &[ProviderSubagentDescriptor],
) -> SessionInsightsView {
    derive_session_insights_borrowed(items, cwd, current_agent, host_agents, provider_subagents)
}

pub(crate) fn derive_session_insights_borrowed<T: std::borrow::Borrow<TimelineItemView>>(
    items: &[T],
    cwd: Option<&str>,
    current_agent: Option<&AgentCardView>,
    host_agents: &[AgentCardView],
    provider_subagents: &[ProviderSubagentDescriptor],
) -> SessionInsightsView {
    let mut plan = SessionPlan::default();
    let mut outline_prompts = Vec::new();
    let mut file_map: HashMap<String, SessionTouchedFileView> = HashMap::new();
    let mut bg_task_order: Vec<String> = Vec::new();
    let mut bg_task_map: HashMap<String, SessionBackgroundTaskView> = HashMap::new();
    let mut subagent_map: HashMap<String, SessionSubagentEntryView> = HashMap::new();
    let mut subagent_key_by_call_id: HashMap<String, String> = HashMap::new();
    let mut detected_local_urls: Vec<String> = Vec::new();
    let mut pr_map: HashMap<String, SessionPullRequestView> = HashMap::new();
    let mut link_map: HashMap<String, SessionLinkView> = HashMap::new();

    let agent_has_live_work =
        current_agent.is_some_and(|a| a.is_session_in_flight() || a.is_awaiting_permission);

    for (index, raw_item_entry) in items.iter().enumerate() {
        let item = raw_item_entry.borrow();
        plan.observe(item, index > 0);
        match item {
            TimelineItemView::UserPrompt {
                seq, text, badges, ..
            } => {
                collect_prose_urls(text, *seq, &mut pr_map, &mut link_map);
                if *seq > 0
                    && let Some(prompt) =
                        TimelineOutlinePrompt::from_user_prompt(*seq, text, badges)
                {
                    outline_prompts.push(SessionOutlinePromptView::from(prompt));
                }
            }
            TimelineItemView::AgentMessage {
                seq,
                kind,
                text,
                permission_context,
                ..
            } => {
                if *seq > 0
                    && let Some(prompt) = TimelineOutlinePrompt::from_agent_message(
                        *seq,
                        *kind,
                        text,
                        permission_context.is_some(),
                    )
                {
                    outline_prompts.push(SessionOutlinePromptView::from(prompt));
                }
            }
            TimelineItemView::AssistantMessage { seq, text, .. } => {
                collect_local_urls(text, &mut detected_local_urls);
                collect_prose_urls(text, *seq, &mut pr_map, &mut link_map);
            }
            TimelineItemView::ToolCall {
                seq,
                call_id,
                status,
                summary_title,
                detail,
                background_task,
                diff_files,
                timestamp_ms,
                ..
            } => {
                match detail {
                    ToolCallDetail::FileRead { path, .. } => {
                        let raw_path = path.trim();
                        if !raw_path.is_empty() {
                            let display_path = strip_workspace_prefix(raw_path, cwd);
                            file_map
                                .entry(display_path.clone())
                                .and_modify(|prev| prev.last_seq = prev.last_seq.max(*seq))
                                .or_insert_with(|| SessionTouchedFileView {
                                    path: raw_path.to_string(),
                                    display_path,
                                    action: SessionTouchedFileAction::Read,
                                    additions: 0,
                                    deletions: 0,
                                    last_seq: *seq,
                                });
                        }
                    }
                    ToolCallDetail::FileEdit { path, .. } => {
                        let raw_path = path.trim();
                        if !matches!(status, ToolCallStatus::Failed | ToolCallStatus::Denied)
                            && !raw_path.is_empty()
                            && !orbit_protocol::looks_like_plan_file_path(raw_path)
                        {
                            let display_path = strip_workspace_prefix(raw_path, cwd);
                            let is_create = is_file_create_detail(summary_title, detail);
                            let add: u32 = diff_files.iter().map(|f| f.additions).sum();
                            let del: u32 = diff_files.iter().map(|f| f.deletions).sum();
                            file_map
                                .entry(display_path.clone())
                                .and_modify(|prev| {
                                    prev.action = if prev.action
                                        == SessionTouchedFileAction::Created
                                        || is_create
                                    {
                                        SessionTouchedFileAction::Created
                                    } else {
                                        SessionTouchedFileAction::Edited
                                    };
                                    prev.additions += add;
                                    prev.deletions += del;
                                    prev.last_seq = prev.last_seq.max(*seq);
                                })
                                .or_insert_with(|| SessionTouchedFileView {
                                    path: raw_path.to_string(),
                                    display_path,
                                    action: if is_create {
                                        SessionTouchedFileAction::Created
                                    } else {
                                        SessionTouchedFileAction::Edited
                                    },
                                    additions: add,
                                    deletions: del,
                                    last_seq: *seq,
                                });
                        }
                    }
                    ToolCallDetail::Shell { output_preview, .. } => {
                        if let Some(out) = output_preview {
                            collect_local_urls(out, &mut detected_local_urls);
                            // Extract PR URLs from shell output (e.g. `gh pr create`), without
                            // flooding `detected_links` with package-registry / git-remote logs.
                            collect_session_urls_from_text(out, *seq, &mut pr_map, None);
                        }
                    }
                    ToolCallDetail::Subagent {
                        child_agent_id,
                        role,
                        prompt_preview,
                    } => {
                        // Filter legacy misclassified subagent management calls (e.g. `manage_subagents`)
                        // stored before strict subagent launch classification.
                        let is_legacy_non_launch_placeholder =
                            child_agent_id.as_deref().is_none_or(str::is_empty)
                                && prompt_preview.trim().is_empty()
                                && role.trim().eq_ignore_ascii_case("subagent");
                        if !is_legacy_non_launch_placeholder {
                            let has_child_id =
                                child_agent_id.as_deref().is_some_and(|s| !s.is_empty());
                            let key = child_agent_id
                                .as_deref()
                                .filter(|s| !s.is_empty())
                                .unwrap_or(call_id.as_str())
                                .to_string();
                            let mut skip_insert = false;
                            if !call_id.is_empty()
                                && let Some(prev_key) =
                                    subagent_key_by_call_id.get(call_id.as_str()).cloned()
                                && prev_key != key
                            {
                                if has_child_id {
                                    subagent_map.remove(&prev_key);
                                } else if subagent_map.get(&prev_key).is_some_and(|prev| {
                                    prev.child_agent_id
                                        .as_deref()
                                        .is_some_and(|s| !s.is_empty())
                                        || prev.status != ToolCallStatus::Running
                                }) {
                                    skip_insert = true;
                                }
                            }
                            if !skip_insert {
                                if !call_id.is_empty() {
                                    subagent_key_by_call_id.insert(call_id.clone(), key.clone());
                                }
                                subagent_map.insert(
                                    key,
                                    SessionSubagentEntryView {
                                        id: call_id.clone(),
                                        role: resolve_subagent_display_role(
                                            role,
                                            Some(prompt_preview.as_str()),
                                        ),
                                        prompt_preview: prompt_preview.clone(),
                                        status: *status,
                                        child_agent_id: child_agent_id.clone(),
                                        provider_subagent_id: None,
                                        last_seq: *seq,
                                        host_id: None,
                                        host_name: None,
                                        parent_agent_id: current_agent.map(|a| a.agent_id.clone()),
                                        parent_host_id: None,
                                        depth: 1,
                                        lineage: Vec::new(),
                                        avatar_slug: None,
                                    },
                                );
                            }
                        }
                    }
                    ToolCallDetail::Search { .. } | ToolCallDetail::Generic { .. } => {}
                }

                // Only include genuinely asynchronous background tasks (never foreground commands,
                // never subagents). Structured `background_task` metadata is authoritative; legacy
                // persisted timelines fall back to strict header-anchored parsing on Shell output.
                if agent_has_live_work
                    && *status == ToolCallStatus::Running
                    && !matches!(detail, ToolCallDetail::Subagent { .. })
                {
                    let resolved_bg = if let Some(bg) = background_task {
                        Some((bg.task_id.clone(), bg.label.clone(), bg.log_path.clone()))
                    } else if let ToolCallDetail::Shell {
                        output_preview: Some(out),
                        ..
                    } = detail
                    {
                        parse_legacy_bg_task_metadata(out)
                            .map(|(tid, lbl, lp)| (Some(tid), lbl, lp))
                    } else {
                        None
                    };

                    if let Some((bg_task_id, bg_label, bg_log_path)) = resolved_bg {
                        let dedup_key = bg_task_id
                            .as_deref()
                            .filter(|s| !s.is_empty())
                            .unwrap_or(call_id.as_str())
                            .to_string();
                        let clean_label =
                            bg_label.as_deref().map(str::trim).filter(|s| !s.is_empty());

                        let is_timer_bg = clean_label
                            .is_some_and(|lbl| format_timer_or_cron_label(lbl).is_some())
                            || matches!(
                                detail,
                                ToolCallDetail::Generic { tool_name, .. }
                                    if is_timer_tool_name(tool_name)
                            )
                            || is_timer_tool_name(summary_title);
                        let bg_kind = if is_timer_bg {
                            SessionBackgroundTaskKind::Timer
                        } else {
                            SessionBackgroundTaskKind::Shell
                        };

                        let (title, subtitle, command, output_preview) = match detail {
                            ToolCallDetail::Shell {
                                command,
                                cwd: shell_cwd,
                                output_preview,
                                ..
                            } => {
                                let first_line = command
                                    .lines()
                                    .map(str::trim)
                                    .find(|l| !l.is_empty())
                                    .unwrap_or("");
                                let title = summarize_background_task_title(
                                    clean_label,
                                    Some(command.as_str()),
                                    summary_title,
                                );
                                let subtitle = shell_cwd
                                    .as_deref()
                                    .map(|c| strip_workspace_prefix(c, cwd))
                                    .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case(&title))
                                    .or_else(|| {
                                        (!first_line.is_empty()
                                            && !first_line.eq_ignore_ascii_case(&title))
                                        .then(|| truncate_with_ellipsis(first_line, 56))
                                        .filter(|s| !s.eq_ignore_ascii_case(&title))
                                    })
                                    .unwrap_or_else(|| {
                                        if title.eq_ignore_ascii_case("Background task") {
                                            String::new()
                                        } else {
                                            "Background task".to_string()
                                        }
                                    });
                                let cmd_opt = (!command.trim().is_empty()).then(|| command.clone());
                                (title, subtitle, cmd_opt, output_preview.clone())
                            }
                            _ => {
                                if is_timer_bg {
                                    let (fallback_title, timer_subtitle, timer_prompt) =
                                        extract_timer_bg_details(detail, clean_label);
                                    let title = if clean_label.is_some() {
                                        summarize_background_task_title(
                                            clean_label,
                                            None,
                                            summary_title,
                                        )
                                    } else {
                                        fallback_title.unwrap_or_else(|| {
                                            summarize_background_task_title(
                                                clean_label,
                                                None,
                                                summary_title,
                                            )
                                        })
                                    };
                                    let subtitle = timer_subtitle
                                        .filter(|s| !s.eq_ignore_ascii_case(&title))
                                        .unwrap_or_else(|| "Timer".to_string());
                                    (title, subtitle, None, timer_prompt)
                                } else {
                                    let title = summarize_background_task_title(
                                        clean_label,
                                        None,
                                        summary_title,
                                    );
                                    let subtitle = if title.eq_ignore_ascii_case("Background task")
                                    {
                                        String::new()
                                    } else {
                                        "Background task".to_string()
                                    };
                                    (title, subtitle, None, None)
                                }
                            }
                        };

                        if let Some(existing) = bg_task_map.get_mut(&dedup_key) {
                            if bg_kind == SessionBackgroundTaskKind::Timer {
                                existing.kind = SessionBackgroundTaskKind::Timer;
                            }
                            if !title.is_empty() && title != "Background task" {
                                existing.title = title;
                            }
                            if !subtitle.is_empty() && subtitle != "Background task" {
                                existing.subtitle = subtitle;
                            }
                            if command.is_some() {
                                existing.command = command;
                            }
                            if output_preview.is_some() {
                                existing.output_preview = output_preview;
                            }
                            if bg_log_path.is_some() {
                                existing.log_path = bg_log_path;
                            }
                            if existing.started_at_ms.is_none() {
                                existing.started_at_ms = *timestamp_ms;
                            }
                        } else {
                            bg_task_order.push(dedup_key.clone());
                            bg_task_map.insert(
                                dedup_key.clone(),
                                SessionBackgroundTaskView {
                                    id: format!("bg:{dedup_key}"),
                                    kind: bg_kind,
                                    title,
                                    subtitle,
                                    status: SessionBackgroundTaskStatus::Running,
                                    started_at_ms: *timestamp_ms,
                                    command,
                                    output_preview,
                                    log_path: bg_log_path,
                                },
                            );
                        }
                    }
                } else if *status != ToolCallStatus::Running {
                    // Clear any previously queued running entry for the same background task ID
                    // or call ID once a terminal tool call update arrives.
                    if let Some(bg_tid) = background_task
                        .as_ref()
                        .and_then(|b| b.task_id.as_deref())
                        .filter(|s| !s.is_empty())
                    {
                        bg_task_map.remove(bg_tid);
                    }
                    bg_task_map.remove(call_id.as_str());
                }
            }
            _ => {}
        }
    }

    let host_agent_ids: HashSet<&str> = host_agents.iter().map(|a| a.agent_id.as_str()).collect();

    if let Some(cur) = current_agent {
        for ag in host_agents {
            if ag.archived_at_rfc3339.is_some() {
                if let Some(existing) = subagent_map.get_mut(&ag.agent_id)
                    && existing.status == ToolCallStatus::Running
                {
                    existing.status = if contains_ascii_case_insensitive(&ag.status_label, "error")
                    {
                        ToolCallStatus::Failed
                    } else {
                        ToolCallStatus::Completed
                    };
                }
                continue;
            }
            if ag.parent_agent_id.as_deref() == Some(cur.agent_id.as_str()) {
                let status = managed_subagent_tool_status(ag);
                if let Some(existing) = subagent_map.get_mut(&ag.agent_id) {
                    existing.status = status;
                    existing.child_agent_id = Some(ag.agent_id.clone());
                    if is_generic_subagent_role(&existing.role) {
                        existing.role = resolve_subagent_display_role(
                            &ag.title,
                            ag.task_summary
                                .as_deref()
                                .or((!existing.prompt_preview.is_empty())
                                    .then_some(existing.prompt_preview.as_str())),
                        );
                    }
                } else {
                    subagent_map.insert(
                        ag.agent_id.clone(),
                        SessionSubagentEntryView {
                            id: ag.agent_id.clone(),
                            role: resolve_subagent_display_role(
                                &ag.title,
                                ag.task_summary.as_deref(),
                            ),
                            prompt_preview: ag.status_label.clone(),
                            status,
                            child_agent_id: Some(ag.agent_id.clone()),
                            provider_subagent_id: None,
                            last_seq: ag.latest_seq,
                            host_id: None,
                            host_name: None,
                            parent_agent_id: ag.parent_agent_id.clone(),
                            parent_host_id: ag.parent_host_id.clone(),
                            depth: 1,
                            lineage: Vec::new(),
                            avatar_slug: None,
                        },
                    );
                }
            }
        }
    }

    let parent_inactive = current_agent.is_some_and(|ag| {
        ag.archived_at_rfc3339.is_some()
            || matches!(
                ag.status,
                orbit_protocol::AgentStatus::Closed | orbit_protocol::AgentStatus::Error { .. }
            )
    });

    for ps in provider_subagents {
        let stale_running_on_inactive_parent =
            ps.status == ProviderSubagentStatus::Running && parent_inactive;
        let status = match ps.status {
            ProviderSubagentStatus::Running if parent_inactive => ToolCallStatus::Completed,
            ProviderSubagentStatus::Running => ToolCallStatus::Running,
            ProviderSubagentStatus::Completed => ToolCallStatus::Completed,
            ProviderSubagentStatus::Failed | ProviderSubagentStatus::Canceled => {
                ToolCallStatus::Failed
            }
        };
        let matched_key = subagent_map
            .iter()
            .find(|(k, v)| {
                k.as_str() == ps.subagent_id
                    || v.id == ps.subagent_id
                    || v.child_agent_id.as_deref() == Some(ps.subagent_id.as_str())
                    || v.provider_subagent_id.as_deref() == Some(ps.subagent_id.as_str())
            })
            .map(|(k, _)| k.clone())
            .or_else(|| {
                // Fallback match for legacy timeline entries whose `child_agent_id` could not be
                // extracted when `invoke_subagent` returned plain text JSON: match an unclaimed
                // non-Orbit entry with the exact same role/title.
                let ps_title = ps.title.trim();
                if ps_title.is_empty() {
                    return None;
                }
                subagent_map
                    .iter()
                    .filter(|(_, v)| {
                        v.provider_subagent_id.is_none()
                            && v.child_agent_id.as_deref().is_none_or(|cid| {
                                !cid.starts_with("ag_") && !host_agent_ids.contains(cid)
                            })
                            && v.role.trim().eq_ignore_ascii_case(ps_title)
                    })
                    .min_by_key(|(_, v)| v.last_seq)
                    .map(|(k, _)| k.clone())
            });
        if let Some(key) = matched_key
            && let Some(existing) = subagent_map.get_mut(&key)
        {
            // A failed `invoke_subagent` tool call never spawned a live subagent; do not let
            // a stale persisted `Running` provider descriptor override the terminal failure.
            // Likewise, ignore `ProviderSubagentStatus::Running` when the owning parent session
            // is archived, Closed, or in Error.
            let preserve_failed_launch = existing.status == ToolCallStatus::Failed
                && ps.status == ProviderSubagentStatus::Running
                && existing.child_agent_id.as_deref() == Some(ps.subagent_id.as_str())
                && !host_agent_ids.contains(ps.subagent_id.as_str());
            if stale_running_on_inactive_parent {
                if existing.status == ToolCallStatus::Running {
                    existing.status = ToolCallStatus::Completed;
                }
            } else if !preserve_failed_launch {
                existing.status = status;
            }
            existing.provider_subagent_id = Some(ps.subagent_id.clone());
            // Native provider subagents carry a provider-side conversation UUID, NOT an Orbit
            // managed agent ID; clear non-host `child_agent_id` so the UI opens the provider
            // subagent timeline instead of looking up a non-existent Orbit agent.
            if existing
                .child_agent_id
                .as_deref()
                .is_some_and(|cid| !host_agent_ids.contains(cid))
            {
                existing.child_agent_id = None;
            }
            if is_generic_subagent_role(&existing.role) {
                let fallback_prompt = ps
                    .subtitle
                    .as_deref()
                    .filter(|s| !s.trim().is_empty())
                    .or((!existing.prompt_preview.trim().is_empty())
                        .then_some(existing.prompt_preview.as_str()));
                existing.role = resolve_subagent_display_role(&ps.title, fallback_prompt);
            }
            if existing.prompt_preview.is_empty()
                && let Some(sub) = ps.subtitle.as_deref().filter(|s| !s.trim().is_empty())
            {
                existing.prompt_preview = sub.to_string();
            }
        } else {
            let key = format!("provider:{}", ps.subagent_id);
            subagent_map.insert(
                key.clone(),
                SessionSubagentEntryView {
                    id: key,
                    role: resolve_subagent_display_role(&ps.title, ps.subtitle.as_deref()),
                    prompt_preview: ps.subtitle.clone().unwrap_or_default(),
                    status,
                    child_agent_id: None,
                    provider_subagent_id: Some(ps.subagent_id.clone()),
                    last_seq: ps.updated_at.timestamp_millis().max(0) as u64,
                    host_id: None,
                    host_name: None,
                    parent_agent_id: current_agent.map(|a| a.agent_id.clone()),
                    parent_host_id: None,
                    depth: 1,
                    lineage: Vec::new(),
                    avatar_slug: None,
                },
            );
        }
    }

    let mut background_tasks: Vec<SessionBackgroundTaskView> = bg_task_order
        .into_iter()
        .filter_map(|key| bg_task_map.remove(&key))
        .collect();

    // Only emit the status-label wakeup/waiting fallback when no structured background task item
    // is already surfaced for the session.
    if background_tasks.is_empty()
        && let Some(cur) = current_agent
        && (cur.is_running || cur.has_background_tasks || cur.is_background_waiting)
    {
        let trimmed = cur.status_label.trim_start();
        let is_waiting_bg = cur.has_background_tasks
            || cur.is_background_waiting
            || contains_ascii_case_insensitive(trimmed, "background task");
        let is_waking = starts_with_ignore_ascii_case(trimmed, "waking")
            && trimmed["waking".len()..].trim_start().starts_with('(');
        if is_waiting_bg || is_waking {
            background_tasks.push(SessionBackgroundTaskView {
                id: format!("wakeup:{}", cur.agent_id),
                kind: SessionBackgroundTaskKind::Wakeup,
                title: cur.status_label.clone(),
                subtitle: if is_waiting_bg {
                    "Waiting for background task".to_string()
                } else {
                    "Autonomous background wakeup".to_string()
                },
                status: SessionBackgroundTaskStatus::Running,
                started_at_ms: None,
                command: None,
                output_preview: None,
                log_path: None,
            });
        }
    }

    let mut touched_files: Vec<SessionTouchedFileView> = file_map.into_values().collect();
    touched_files.sort_by(|a, b| {
        let a_edit = u8::from(a.action != SessionTouchedFileAction::Read);
        let b_edit = u8::from(b.action != SessionTouchedFileAction::Read);
        b_edit
            .cmp(&a_edit)
            .then_with(|| b.last_seq.cmp(&a.last_seq))
    });

    let parent_foreground_settled = current_agent.is_some_and(|a| {
        !a.is_foreground_running
            && !(a.is_running && !a.is_background_waiting && !a.has_background_tasks)
            && !a.is_awaiting_permission
    });
    if parent_foreground_settled {
        for entry in subagent_map.values_mut() {
            if entry.child_agent_id.is_none()
                && entry.provider_subagent_id.is_none()
                && entry.status == ToolCallStatus::Running
            {
                entry.status = ToolCallStatus::Completed;
            }
        }
    }

    let mut subagents: Vec<SessionSubagentEntryView> = subagent_map.into_values().collect();
    subagents.sort_by(|a, b| {
        let a_run = u8::from(a.status == ToolCallStatus::Running);
        let b_run = u8::from(b.status == ToolCallStatus::Running);
        b_run.cmp(&a_run).then_with(|| b.last_seq.cmp(&a.last_seq))
    });
    assign_subagent_entry_avatars(&mut subagents);

    let mut pull_requests: Vec<SessionPullRequestView> = pr_map.into_values().collect();
    pull_requests.sort_by(|a, b| {
        b.last_seq
            .cmp(&a.last_seq)
            .then_with(|| b.number.cmp(&a.number))
    });
    pull_requests.truncate(12);

    let mut detected_links: Vec<SessionLinkView> = link_map.into_values().collect();
    detected_links.sort_by(|a, b| b.last_seq.cmp(&a.last_seq).then_with(|| a.url.cmp(&b.url)));
    detected_links.truncate(16);

    outline_prompts.sort_by_key(|prompt| prompt.seq);
    outline_prompts.dedup_by_key(|prompt| prompt.seq);
    SessionInsightsView {
        outline_prompts,
        plan_steps: plan.steps,
        touched_files,
        background_tasks,
        subagents,
        ancestor_lineage: Vec::new(),
        detected_local_urls,
        pull_requests,
        detected_links,
    }
}

/// Build a concise, bounded read-only context summary of the active session for `/btw` side questions.
pub fn build_side_question_context_summary(
    cwd: &str,
    branch_name: Option<&str>,
    items: &[TimelineItemView],
    git_status: Option<&GitStatusSnapshot>,
) -> String {
    let mut sections: Vec<String> = Vec::new();
    let display_cwd = if cwd.trim().is_empty() { "~" } else { cwd };
    let branch_suffix = branch_name
        .filter(|b| !b.trim().is_empty())
        .map(|b| format!(" (branch: {b})"))
        .unwrap_or_default();
    sections.push(format!("Workspace: {display_cwd}{branch_suffix}"));

    if let Some(status) = git_status
        && !status.files.is_empty()
    {
        let total = status.files.len();
        let list: String = status
            .files
            .iter()
            .take(20)
            .map(|f| format!("{} {}", f.status, f.path))
            .collect::<Vec<_>>()
            .join(", ");
        sections.push(format!("Modified files ({total}): {list}"));
    }

    let relevant: Vec<&TimelineItemView> = items
        .iter()
        .filter(|it| match it {
            TimelineItemView::UserPrompt { .. } | TimelineItemView::AssistantMessage { .. } => true,
            TimelineItemView::ToolCall { detail, .. } => matches!(
                detail,
                ToolCallDetail::FileEdit { .. } | ToolCallDetail::Shell { .. }
            ),
            _ => false,
        })
        .collect();

    let start_idx = relevant.len().saturating_sub(18);
    let mut recent_exchanges: Vec<String> = Vec::new();
    for it in &relevant[start_idx..] {
        match it {
            TimelineItemView::UserPrompt { text, .. } => {
                let snippet = truncate_chars_head(text.trim(), 700);
                recent_exchanges.push(format!("User: {snippet}"));
            }
            TimelineItemView::AssistantMessage { text, .. } => {
                let snippet = truncate_chars_head(text.trim(), 1200);
                recent_exchanges.push(format!("Assistant: {snippet}"));
            }
            TimelineItemView::ToolCall { status, detail, .. } => {
                let status_str = match status {
                    ToolCallStatus::Running => "running",
                    ToolCallStatus::Completed => "completed",
                    ToolCallStatus::Failed => "failed",
                    ToolCallStatus::Denied => "denied",
                };
                match detail {
                    ToolCallDetail::FileEdit { path, .. } => {
                        let rel = strip_workspace_prefix(path, Some(cwd));
                        recent_exchanges.push(format!("Tool [edit {rel}] ({status_str})"));
                    }
                    ToolCallDetail::Shell {
                        command, exit_code, ..
                    } => {
                        let cmd = truncate_chars_head(command, 140);
                        let exit_suffix =
                            exit_code.map(|c| format!(" exit={c}")).unwrap_or_default();
                        recent_exchanges
                            .push(format!("Tool [shell: {cmd}] ({status_str}{exit_suffix})"));
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }

    if !recent_exchanges.is_empty() {
        recent_exchanges.shrink_to_fit();
        sections.push(format!(
            "Recent conversation trace:\n{}",
            recent_exchanges.join("\n\n")
        ));
    }

    truncate_chars_tail(&sections.join("\n\n"), 10_500)
}

fn lowercase_clause_lead(clause: &str) -> String {
    let mut chars = clause.chars();
    let Some(first) = chars.next() else {
        return String::new();
    };
    let mut out = first.to_lowercase().collect::<String>();
    out.push_str(chars.as_str());
    out
}

fn push_unique(vec: &mut Vec<String>, val: &str) {
    if !vec.iter().any(|existing| existing == val) {
        vec.push(val.to_string());
    }
}

fn humanize_identifier(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return raw.to_string();
    }
    let mut spaced = String::with_capacity(trimmed.len() + 4);
    let mut prev_lower_or_digit = false;
    for ch in trimmed.chars() {
        if matches!(ch, '.' | '_' | '-') {
            spaced.push(' ');
            prev_lower_or_digit = false;
            continue;
        }
        if prev_lower_or_digit && ch.is_ascii_uppercase() {
            spaced.push(' ');
        }
        prev_lower_or_digit = ch.is_ascii_lowercase() || ch.is_ascii_digit();
        spaced.push(ch);
    }
    let clean = spaced.split_whitespace().collect::<Vec<_>>().join(" ");
    if clean.is_empty() {
        return raw.to_string();
    }
    let mut chars = clean.chars();
    let Some(first) = chars.next() else {
        return raw.to_string();
    };
    let mut out = first.to_uppercase().collect::<String>();
    out.push_str(&chars.as_str().to_lowercase());
    out
}

fn format_server_title(raw_server: &str) -> String {
    let mut base = raw_server;
    if starts_with_ignore_ascii_case(base, "plugin_") {
        let after_plugin = &base[7..];
        if let Some(underscore_idx) = after_plugin.find('_')
            && underscore_idx > 0
            && underscore_idx + 1 < after_plugin.len()
        {
            base = &after_plugin[underscore_idx + 1..];
        }
    }
    let replaced: String = base
        .chars()
        .map(|c| if matches!(c, '.' | '_' | '-') { ' ' } else { c })
        .collect();
    let parts: Vec<&str> = replaced.split_whitespace().collect();
    if parts.is_empty() {
        return raw_server.to_string();
    }
    parts
        .into_iter()
        .map(|part| {
            if part.len() <= 3
                && matches!(
                    part.to_ascii_lowercase().as_str(),
                    "gh" | "pr" | "ci" | "db" | "ui" | "ai" | "os" | "ip"
                )
            {
                part.to_ascii_uppercase()
            } else {
                let mut chars = part.chars();
                match chars.next() {
                    Some(f) => {
                        let mut s = f.to_uppercase().collect::<String>();
                        s.push_str(chars.as_str());
                        s
                    }
                    None => String::new(),
                }
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn strip_markdown_line_prefix(trimmed: &str) -> String {
    let mut s = trimmed;
    // Heading `^#{1,6}\s+`
    let hash_count = s.bytes().take_while(|b| *b == b'#').count();
    if (1..=6).contains(&hash_count) {
        let after = &s[hash_count..];
        if after.chars().next().is_some_and(char::is_whitespace) {
            s = after.trim_start();
        }
    }

    // Bullet `^[-*+]\s+` or numbered `^\d{1,3}\.\s+`
    if let Some(after_bullet) = s.strip_prefix(['-', '*', '+'])
        && after_bullet.chars().next().is_some_and(char::is_whitespace)
    {
        s = after_bullet.trim_start();
    } else {
        let digits = s.bytes().take_while(u8::is_ascii_digit).count();
        if (1..=3).contains(&digits)
            && let Some(after_dot) = s[digits..].strip_prefix('.')
            && after_dot.chars().next().is_some_and(char::is_whitespace)
        {
            s = after_dot.trim_start();
        }
    }

    // Blockquote `^>\s*`
    if let Some(after_quote) = s.strip_prefix('>') {
        s = after_quote.trim_start();
    }

    s.to_string()
}

fn strip_markdown_links(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while !rest.is_empty() {
        let link_prefix = if let Some(after_bang) = rest.strip_prefix("![") {
            Some(after_bang)
        } else {
            rest.strip_prefix('[')
        };

        if let Some(after_open) = link_prefix
            && let Some(close_bracket) = after_open.find(']')
        {
            let label = &after_open[..close_bracket];
            let after_close = &after_open[close_bracket + 1..];
            if let Some(after_paren) = after_close.strip_prefix('(')
                && let Some(close_paren) = after_paren.find(')')
            {
                out.push_str(label);
                rest = &after_paren[close_paren + 1..];
                continue;
            }
        }

        if let Some(ch) = rest.chars().next() {
            out.push(ch);
            rest = &rest[ch.len_utf8()..];
        } else {
            break;
        }
    }
    out
}

fn starts_with_ignore_ascii_case(haystack: &str, prefix: &str) -> bool {
    haystack.len() >= prefix.len()
        && haystack.is_char_boundary(prefix.len())
        && haystack[..prefix.len()].eq_ignore_ascii_case(prefix)
}

fn contains_ascii_case_insensitive(haystack: &str, needle_lower: &str) -> bool {
    haystack.to_ascii_lowercase().contains(needle_lower)
}

fn contains_word(haystack: &str, phrase: &str) -> bool {
    let mut offset = 0;
    while let Some(pos) = haystack[offset..].find(phrase) {
        let abs = offset + pos;
        let end = abs + phrase.len();
        let before_ok = if abs == 0 {
            true
        } else {
            haystack[..abs]
                .chars()
                .next_back()
                .is_none_or(|c| !c.is_alphanumeric() && c != '_')
        };
        let after_ok = if end >= haystack.len() {
            true
        } else {
            haystack[end..]
                .chars()
                .next()
                .is_none_or(|c| !c.is_alphanumeric() && c != '_')
        };
        if before_ok && after_ok {
            return true;
        }
        offset = abs + 1;
        while offset < haystack.len() && !haystack.is_char_boundary(offset) {
            offset += 1;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use orbit_protocol::QuestionItem;

    use super::*;
    use crate::render::{DiffLineKind, DiffLineView};

    fn make_tool(
        seq: u64,
        status: ToolCallStatus,
        summary_title: &str,
        detail: ToolCallDetail,
        diff_files: Vec<DiffFileView>,
        ts: i64,
    ) -> TimelineItemView {
        TimelineItemView::ToolCall {
            turn_id: None,
            seq,
            call_id: format!("tc_{seq}"),
            status,
            summary_title: summary_title.to_string(),
            detail,
            background_task: None,
            step_descriptor: None,
            diff_files,
            timestamp_ms: Some(ts),
        }
    }

    #[test]
    fn plan_snapshots_replace_atomically_and_keep_ids_when_reordered() {
        use SessionPlanStepStatus::*;
        let agy = plan_tool(
            1,
            "Run default_api: update_steps",
            r#"{"steps":[
            {"title":"A","status":"done"},{"title":"B","status":"running"},
            {"title":"C","status":"canceled"},{"title":"D","status":"error"},
            {"title":"E","status":"unknown"},{"title":"A","status":"pending"}]}"#,
        );
        let first = plan_steps(std::slice::from_ref(&agy));
        assert_eq!(
            first.iter().map(|s| s.status).collect::<Vec<_>>(),
            [Completed, InProgress, Skipped, Failed, Pending, Pending]
        );
        assert_ne!(first[0].id, first[5].id);

        let codex = plan_tool(
            2,
            "codex/update_plan",
            r#"{"explanation":"reordered","plan":[{"step":"B","status":"completed"},{"step":"A","status":"in_progress"}]}"#,
        );
        let items = [agy, codex];
        let second = plan_steps(&items);
        assert_eq!(second.len(), 2);
        assert_eq!((&second[0].id, second[0].status), (&first[1].id, Completed));
        assert_eq!(
            (&second[1].id, second[1].status),
            (&first[0].id, InProgress)
        );
        assert!(second.iter().all(|s| s.updated_seq == 2));
    }

    fn plan_tool(seq: u64, name: &str, args: &str) -> TimelineItemView {
        make_tool(
            seq,
            ToolCallStatus::Completed,
            name,
            ToolCallDetail::Generic {
                tool_name: name.to_owned(),
                arguments_json: args.to_owned(),
            },
            Vec::new(),
            0,
        )
    }

    fn plan_notice(seq: u64, message: &str) -> TimelineItemView {
        TimelineItemView::Notice {
            turn_id: None,
            seq,
            level: "info".into(),
            message: message.to_owned(),
            retry: None,
            timestamp_ms: None,
        }
    }

    fn plan_prompt(seq: u64) -> TimelineItemView {
        TimelineItemView::UserPrompt {
            turn_id: None,
            seq,
            message_id: format!("prompt-{seq}"),
            text: String::new(),
            display_text: String::new(),
            slash_directive: None,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: None,
        }
    }

    fn plan_steps(items: &[TimelineItemView]) -> Vec<SessionPlanStepView> {
        derive_session_insights(items, None, None, &[], &[]).plan_steps
    }

    #[test]
    fn plan_todowrite_and_acp_replay_exact_notice_markers() {
        use SessionPlanStepStatus::*;
        let mut items = vec![plan_tool(
            1,
            "todo_write",
            r#"{"todos":[{"content":" Build ","id":"abc","status":"in_progress","activeForm":"Building"}]}"#,
        )];
        assert_eq!(
            plan_steps(&items),
            [SessionPlanStepView {
                title: "Build".into(),
                id: "abc".into(),
                status: InProgress,
                active_form: Some("Building".into()),
                updated_seq: 1,
            }]
        );
        items.push(plan_notice(
            2,
            "Plan:\n[x] Shipped\n[~] Verify\non device\n[ ] Await review\n[-] Skip\n[!] Retry",
        ));
        let steps = plan_steps(&items);
        assert_eq!(
            steps
                .iter()
                .map(|s| (s.title.as_str(), s.status))
                .collect::<Vec<_>>(),
            [
                ("Shipped", Completed),
                ("Verify\non device", InProgress),
                ("Await review", Pending),
                ("Skip", Skipped),
                ("Retry", Failed)
            ]
        );
        assert!(
            steps
                .iter()
                .all(|s| s.active_form.is_none() && s.updated_seq == 2)
        );
        items.push(plan_notice(3, "Plan:\n"));
        assert!(plan_steps(&items).is_empty());
    }

    #[test]
    fn plan_task_updates_patch_delete_and_preserve_sequential_ids() {
        let mut items = vec![
            plan_tool(
                1,
                "TaskCreate",
                r#"{"subject":"Compile","description":"test","activeForm":"Compiling"}"#,
            ),
            plan_tool(2, "TaskCreate", r#"{"subject":"Test"}"#),
            plan_tool(3, "TaskUpdate", r#"{"taskId":"1","status":"in_progress"}"#),
            plan_tool(
                4,
                "TaskUpdate",
                r#"{"taskId":"1","subject":"Rebuild","activeForm":"Rebuilding"}"#,
            ),
            plan_tool(5, "TaskUpdate", r#"{"taskId":"2","status":"deleted"}"#),
            plan_tool(6, "TaskUpdate", r#"{"taskId":"missing","status":"failed"}"#),
            plan_tool(7, "TaskList", "{}"),
        ];
        let steps = plan_steps(&items);
        assert_eq!(
            steps,
            [SessionPlanStepView {
                id: "1".into(),
                title: "Rebuild".into(),
                active_form: Some("Rebuilding".into()),
                status: SessionPlanStepStatus::InProgress,
                updated_seq: 4,
            }]
        );
        let third = plan_tool(8, "TaskCreate", r#"{"subject":"Ship"}"#);
        items.extend([third.clone(), third]);
        let steps = plan_steps(&items);
        assert_eq!(steps.len(), 2);
        assert_eq!(steps[1].id, "3");
        assert_eq!(steps[1].status, SessionPlanStepStatus::Pending);
        items.push(plan_tool(
            9,
            "TaskUpdate",
            r#"{"taskId":"1","status":"deleted"}"#,
        ));
        items.push(plan_tool(
            10,
            "TaskUpdate",
            r#"{"taskId":"3","status":"deleted"}"#,
        ));
        assert!(plan_steps(&items).is_empty());
    }

    #[test]
    fn plan_task_create_uses_available_result_id_before_falling_back() {
        let items = [
            plan_tool(
                1,
                "TaskCreate",
                r#"{"subject":"A","output_preview":"Task #17 created successfully: A"}"#,
            ),
            plan_tool(
                2,
                "TaskCreate",
                r#"{"subject":"B","output_preview":"{\"task\":{\"id\":\"abc\"}}"}"#,
            ),
            plan_tool(
                3,
                "TaskCreate",
                r#"{"subject":"C","output_preview":{"task":{"id":"21"}}}"#,
            ),
            plan_tool(
                4,
                "TaskCreate",
                r#"{"subject":"Ticket #99","output_preview":"unrelated #99"}"#,
            ),
            plan_tool(5, "TaskUpdate", r#"{"taskId":"abc","status":"completed"}"#),
        ];
        let steps = plan_steps(&items);
        assert_eq!(
            steps.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(),
            ["17", "abc", "21", "22"]
        );
        assert_eq!(steps[1].status, SessionPlanStepStatus::Completed);
    }

    #[test]
    fn plan_survives_turn_boundary_until_a_new_plan_is_created() {
        let mut items = vec![
            plan_prompt(1),
            plan_tool(2, "TaskCreate", r#"{"subject":"Old"}"#),
            plan_prompt(3),
            plan_tool(4, "TaskUpdate", r#"{"taskId":"1","status":"completed"}"#),
        ];
        assert_eq!(
            plan_steps(&items)[0].status,
            SessionPlanStepStatus::Completed
        );
        items.push(plan_tool(5, "TaskCreate", r#"{"subject":"New"}"#));
        let steps = plan_steps(&items);
        assert_eq!(steps.len(), 1);
        assert_eq!(
            (steps[0].id.as_str(), steps[0].title.as_str()),
            ("2", "New")
        );
        items.push(plan_prompt(6));
        items.push(plan_notice(7, "Plan:\n[~] From ACP"));
        let steps = plan_steps(&items);
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].title, "From ACP");
    }

    #[test]
    fn plan_rejects_partial_malformed_denied_and_unrelated_updates() {
        let mut items = vec![plan_notice(1, "Plan:\n[~] Keep")];
        let original = plan_steps(&items);
        let mut failed = plan_tool(2, "update_plan", r#"{"plan":[]}"#);
        if let TimelineItemView::ToolCall { status, .. } = &mut failed {
            *status = ToolCallStatus::Failed;
        }
        let mut denied = plan_tool(3, "TodoWrite", r#"{"todos":[]}"#);
        if let TimelineItemView::ToolCall { status, .. } = &mut denied {
            *status = ToolCallStatus::Denied;
        }
        items.extend([
            failed,
            denied,
            plan_prompt(4),
            plan_tool(5, "update_steps", r#"{"steps":[{"title":"partial"}"#),
            plan_tool(6, "TodoWrite", r#"{"todos":[{"content":"valid"},{}]}"#),
            plan_tool(7, "TaskCreate", r#"{"description":"missing subject"}"#),
            plan_tool(8, "TodoWrite", r#"{"todos":null}"#),
            plan_tool(
                9,
                "TodoWrite",
                r#"{"todos":[{"id":"dup","content":"A"},{"id":"dup","content":"B"}]}"#,
            ),
            plan_tool(10, "pretend_update_plan", r#"{"plan":[]}"#),
            plan_notice(11, "prefix Plan:\n[ ] ignore"),
            plan_notice(12, "Plan:\nmalformed"),
        ]);
        assert_eq!(plan_steps(&items), original);
        items.push(plan_tool(13, "mcp__agent__update_plan", r#"{"plan":[]}"#));
        assert!(plan_steps(&items).is_empty());
    }

    #[test]
    fn plan_work_steps_have_quiet_labels_and_keep_failures_visible() {
        let mut items = Vec::new();
        for name in [
            "Run update_steps",
            "mcp__agent__update_plan",
            "TodoWrite",
            "TaskCreate",
            "TaskUpdate",
        ] {
            let item = plan_tool(1, name, "{}");
            let summary = summarize_work_items(std::slice::from_ref(&item), None);
            assert_eq!(summary.label, "Updated plan");
            let descriptor = describe_tool_step(&item, None).expect("tool descriptor");
            assert_eq!(descriptor.verb, "Updated plan");
            assert!(descriptor.target.is_empty());
            items.push(item);
        }
        assert_eq!(summarize_work_items(&items, None).label, "Updated plan");
        let mut item = plan_tool(1, "TaskUpdate", "{}");
        for (next, label) in [
            (ToolCallStatus::Running, "Updating plan…"),
            (ToolCallStatus::Failed, "Plan update failed"),
        ] {
            if let TimelineItemView::ToolCall { status, .. } = &mut item {
                *status = next;
            }
            let summary = summarize_work_items(std::slice::from_ref(&item), None);
            assert_eq!(summary.live_label, label);
            assert_eq!(summary.label, label);
            assert_eq!(
                summary.label_includes_failure,
                next == ToolCallStatus::Failed
            );
        }
    }

    #[test]
    fn plan_json_accepts_legacy_snapshots_and_omits_empty_fields() {
        let legacy = serde_json::to_value(SessionInsightsView::default()).expect("legacy insights");
        assert!(legacy.get("plan_steps").is_none());
        let saved: SessionInsightsView =
            serde_json::from_value(legacy).expect("compatible insights");
        assert!(saved.plan_steps.is_empty());
        let views =
            derive_session_insights(&[plan_notice(9, "Plan:\n[~] Build")], None, None, &[], &[]);
        let json = serde_json::to_value(&views).expect("insights with plan");
        let first = &json["plan_steps"][0];
        assert_eq!(first["status"], "in_progress");
        assert_eq!(first["updated_seq"], 9);
        assert!(first.get("active_form").is_none());
        assert_eq!(
            serde_json::from_value::<SessionInsightsView>(json).expect("read"),
            views
        );
    }

    #[test]
    fn single_tool_calls_and_step_descriptors_match_desktop() {
        let read_item = make_tool(
            1,
            ToolCallStatus::Completed,
            "Read file",
            ToolCallDetail::FileRead {
                path: "/workspace/orbit/src/omni-composer.tsx".into(),
                start_line: Some(10),
                end_line: Some(45),
            },
            Vec::new(),
            1000,
        );
        let desc = describe_tool_step(&read_item, Some("/workspace/orbit")).expect("desc");
        assert_eq!(desc.kind, ToolStepKind::FileRead);
        assert_eq!(desc.verb, "Read");
        assert_eq!(desc.target, "src/omni-composer.tsx");
        assert_eq!(desc.secondary_meta.as_deref(), Some("L10–45"));

        let summary = summarize_work_items(&[read_item], None);
        assert_eq!(summary.label, "Read omni-composer.tsx");
        assert!(!summary.label_includes_failure);

        let failed_shell = make_tool(
            2,
            ToolCallStatus::Failed,
            "$ cargo test",
            ToolCallDetail::Shell {
                command: "cargo test".into(),
                cwd: None,
                exit_code: Some(101),
                output_preview: Some("test failed".into()),
            },
            Vec::new(),
            2000,
        );
        let shell_summary = summarize_work_items(&[failed_shell], None);
        assert_eq!(shell_summary.label, "Command failed");
        assert!(shell_summary.label_includes_failure);
    }

    #[test]
    fn multi_tool_category_bucketing_prioritizes_and_collapses_overflow() {
        let items = vec![
            make_tool(
                1,
                ToolCallStatus::Completed,
                "Read a",
                ToolCallDetail::FileRead {
                    path: "/repo/a.rs".into(),
                    start_line: None,
                    end_line: None,
                },
                Vec::new(),
                1000,
            ),
            make_tool(
                2,
                ToolCallStatus::Completed,
                "Edit a",
                ToolCallDetail::FileEdit {
                    path: "/repo/a.rs".into(),
                    unified_diff: None,
                },
                Vec::new(),
                1500,
            ),
            make_tool(
                3,
                ToolCallStatus::Completed,
                "Edit b",
                ToolCallDetail::FileEdit {
                    path: "/repo/b.rs".into(),
                    unified_diff: None,
                },
                Vec::new(),
                2000,
            ),
            make_tool(
                4,
                ToolCallStatus::Completed,
                "$ cargo check",
                ToolCallDetail::Shell {
                    command: "cargo check".into(),
                    cwd: None,
                    exit_code: Some(0),
                    output_preview: None,
                },
                Vec::new(),
                2500,
            ),
        ];

        // 3 categories (edit tier 1, explore tier 3, shell tier 4) -> count-free natural clauses
        let three_cat = summarize_work_items(&items, None);
        assert_eq!(three_cat.label, "Edited files, read a file, ran a command");

        // 2 categories (edit + shell) -> exact `Edited files, ran a command`
        let two_cat = summarize_work_items(&items[1..], None);
        assert_eq!(two_cat.label, "Edited files, ran a command");

        // 4 categories -> lists all categories without numeric counts or `and N more steps`
        let mut four_cat_items = items;
        four_cat_items.push(make_tool(
            5,
            ToolCallStatus::Completed,
            "mcp__github__list_pulls",
            ToolCallDetail::Generic {
                tool_name: "mcp__github__list_pulls".into(),
                arguments_json: "{}".into(),
            },
            Vec::new(),
            3000,
        ));
        let four_cat = summarize_work_items(&four_cat_items, None);
        assert_eq!(
            four_cat.label,
            "Edited files, used Github integration, read a file, ran a command"
        );
    }

    #[test]
    fn stage_turn_auto_folding_thought_duration_and_active_running_guard() {
        let diff_file = DiffFileView {
            path: "src/lib.rs".into(),
            additions: 5,
            deletions: 2,
            lines: vec![DiffLineView {
                kind: DiffLineKind::Added,
                old_line: None,
                new_line: Some(1),
                content: "pub mod stage;".into(),
                tokens: Vec::new(),
                inline_changes: Vec::new(),
            }],
        };

        // Settled turn with 6s thinking -> tool call -> terminal reply, plus a pending permission!
        let items = vec![
            TimelineItemView::UserPrompt {
                seq: 1,
                turn_id: None,
                message_id: "m1".into(),
                text: "Implement stage module".into(),
                display_text: "Implement stage module".into(),
                slash_directive: None,
                badges: Vec::new(),
                inferred_badges: Vec::new(),
                blocks: Vec::new(),
                timestamp_ms: Some(10_000),
            },
            TimelineItemView::AssistantThinking {
                seq: 2,
                turn_id: None,
                item_id: "th1".into(),
                text: "### Planning\nLet's design [stage.rs](file:///src/stage.rs) carefully."
                    .into(),
                timestamp_ms: Some(11_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 3,
                turn_id: None,
                item_id: "a1".into(),
                text: "Done!".into(),
                streaming: false,
                blocks: Vec::new(),
                timestamp_ms: Some(17_000),
            },
            // Turn 2: running tool call + unresolved permission & question
            TimelineItemView::UserPrompt {
                seq: 4,
                turn_id: None,
                message_id: "m2".into(),
                text: "Edit lib.rs".into(),
                display_text: "Edit lib.rs".into(),
                slash_directive: None,
                badges: Vec::new(),
                inferred_badges: Vec::new(),
                blocks: Vec::new(),
                timestamp_ms: Some(20_000),
            },
            make_tool(
                5,
                ToolCallStatus::Running,
                "Editing lib.rs",
                ToolCallDetail::FileEdit {
                    path: "/repo/src/lib.rs".into(),
                    unified_diff: Some("@@ -1 +1 @@\n+pub mod stage;".into()),
                },
                vec![diff_file],
                22_000,
            ),
            TimelineItemView::PermissionRequest {
                seq: 6,
                turn_id: None,
                request_id: "perm_1".into(),
                title: "Allow command".into(),
                detail: ToolCallDetail::Shell {
                    command: "rm -rf target".into(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                resolved_decision: None,
                guardian_assessment: None,
                plan_approval: None,
                diff_files: Vec::new(),
                timestamp_ms: Some(23_000),
            },
            TimelineItemView::QuestionRequest {
                seq: 7,
                turn_id: None,
                request_id: "q_1".into(),
                questions: vec![QuestionItem {
                    id: "q1".into(),
                    header: None,
                    question: "Proceed?".into(),
                    options: vec!["Yes".into(), "No".into()],
                    is_multi_select: false,
                }],
                resolved_answers: None,
                timestamp_ms: Some(23_500),
            },
        ];

        let (turns, perms, questions, session_diffs) =
            process_timeline_for_stage(&items, Some("/repo"));
        assert_eq!(turns.len(), 2);
        assert_eq!(perms.len(), 1);
        assert_eq!(questions.len(), 1);
        assert_eq!(session_diffs.len(), 1);

        // Turn 1: settled pure-thinking pre-reply folds to "Thought for 6s" with terminal_reply present
        let t1 = &turns[0];
        assert_eq!(t1.thought_duration_ms, Some(6_000));
        assert_eq!(t1.turn_duration_ms, Some(7_000));
        assert_eq!(t1.work_summary_label, "Thought for 6s");
        assert!(t1.terminal_reply.is_some());
        assert_eq!(t1.folded_steps.len(), 1);
        assert!(!t1.has_active_item);

        // Turn 2: running tool call -> no terminal_reply, active item true, live_label "Editing lib.rs…"
        let t2 = &turns[1];
        assert!(t2.terminal_reply.is_none());
        assert!(t2.has_active_item);
        assert_eq!(t2.work_summary_live_label, "Editing lib.rs…");
        assert_eq!(t2.turn_diffs.len(), 1);
        assert_eq!(t2.turn_diffs[0].path, "src/lib.rs");
        assert_eq!(t2.turn_diffs[0].additions, 5);
    }

    #[test]
    fn wakeup_live_detail_work_duration_compactions_and_insights_match_desktop() {
        use orbit_protocol::{AgentStatus, ProviderKind, SessionMode};

        let items = vec![
            TimelineItemView::UserPrompt {
                seq: 1,
                turn_id: None,
                message_id: "m1".into(),
                text: "Start task".into(),
                display_text: "Start task".into(),
                slash_directive: None,
                badges: Vec::new(),
                inferred_badges: Vec::new(),
                blocks: Vec::new(),
                timestamp_ms: Some(1_000),
            },
            TimelineItemView::AssistantThinking {
                seq: 2,
                turn_id: None,
                item_id: "th1".into(),
                text: "## Inspecting codebase\nChecking modules".into(),
                timestamp_ms: Some(2_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 3,
                turn_id: None,
                item_id: "a1".into(),
                text: "Interim reply at http://0.0.0.0:5173/app!".into(),
                streaming: false,
                blocks: Vec::new(),
                timestamp_ms: Some(5_000),
            },
            TimelineItemView::Notice {
                seq: 4,
                turn_id: None,
                level: "wakeup".into(),
                message: "Resumed from background timer".into(),
                retry: None,
                timestamp_ms: Some(6_000),
            },
            TimelineItemView::Notice {
                seq: 5,
                turn_id: None,
                level: "info".into(),
                message: "Compacted conversation history".into(),
                retry: None,
                timestamp_ms: Some(7_000),
            },
            make_tool(
                6,
                ToolCallStatus::Running,
                "Running cargo test --workspace",
                ToolCallDetail::Shell {
                    command: "cargo test --workspace".into(),
                    cwd: Some("/repo/crates".into()),
                    exit_code: None,
                    output_preview: Some("listening on http://127.0.0.1:8080/".into()),
                },
                Vec::new(),
                8_000,
            ),
            make_tool(
                7,
                ToolCallStatus::Completed,
                "Subagent review",
                ToolCallDetail::Subagent {
                    child_agent_id: Some("child_1".into()),
                    role: "Reviewer".into(),
                    prompt_preview: "Audit stage".into(),
                },
                Vec::new(),
                9_000,
            ),
        ];

        let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
        assert_eq!(turns.len(), 1);
        let t = &turns[0];
        assert!(t.terminal_reply.is_none());
        assert!(t.last_assistant_reply.is_some());
        assert_eq!(t.compactions.len(), 1);
        assert!(matches!(
            t.live_segments.iter().find(|s| matches!(s, TurnLiveSegmentView::Wakeup { .. })),
            Some(TurnLiveSegmentView::Wakeup { label, .. }) if label == "Resumed from background timer"
        ));

        // Thinking only group should emit live_label="Thinking…" without a truncated headline subtitle
        let thinking_only = vec![items[1].clone()];
        let think_sum = summarize_work_items(&thinking_only, None);
        assert_eq!(think_sum.live_label, "Thinking…");
        assert_eq!(think_sum.live_detail, None);

        let cur_agent = AgentCardView {
            agent_id: "parent_1".into(),
            workspace_id: "ws_1".into(),
            cwd: "/repo".into(),
            title: "Main".into(),
            provider: ProviderKind::ClaudeCode,
            provider_label: "Claude Code".into(),
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status: AgentStatus::AutonomousWakeup {
                source: "cron".into(),
                turn_id: "wk_cron".into(),
            },
            status_label: "Waking (cron)".into(),
            is_running: true,
            is_foreground_running: true,
            is_background_waiting: false,
            supports_fast_mode: false,
            has_background_tasks: false,
            has_armed_timers: false,
            has_running_subagents: false,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            is_awaiting_permission: false,
            parent_agent_id: None,
            parent_host_id: None,
            profile_id: None,
            background: false,
            auto_archive: false,
            attention: orbit_protocol::AttentionState::None,
            archived_at_rfc3339: None,
            labels: HashMap::new(),
            latest_seq: 7,
            created_at_rfc3339: None,
            last_human_prompt_at_rfc3339: None,
            updated_at_rfc3339: "2026-11-20T00:00:00Z".into(),
            is_pinned: false,
            seen_seq: 0,
            read_seq: 0,
            is_unread: false,
            queued_prompts: Vec::new(),
            rejected_queue_ids: Vec::new(),
            handle: None,
            cluster_suggestion: None,
            worktree_branch: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
        };
        let insights = derive_session_insights(&items, Some("/repo"), Some(&cur_agent), &[], &[]);
        assert_eq!(
            insights.detected_local_urls,
            vec![
                "http://localhost:5173/app".to_string(),
                "http://127.0.0.1:8080/".to_string()
            ]
        );
        // Foreground running shell (`cargo test --workspace`) must NOT leak into background_tasks;
        // only the autonomous wakeup fallback is surfaced when no structured bg task is present.
        assert_eq!(insights.background_tasks.len(), 1);
        assert_eq!(
            insights.background_tasks[0].kind,
            SessionBackgroundTaskKind::Wakeup
        );
        assert_eq!(insights.subagents.len(), 1);

        let ctx = build_side_question_context_summary("/repo", Some("main"), &items, None);
        assert!(ctx.contains("Workspace: /repo (branch: main)"));
        assert!(ctx.contains("Tool [shell: cargo test --workspace] (running)"));
    }

    #[test]
    fn streaming_seq_updates_preserve_stable_turn_and_segment_keys() {
        let initial = vec![
            TimelineItemView::AssistantThinking {
                seq: 1,
                turn_id: None,
                item_id: "think_1".into(),
                text: "Scanning modules".into(),
                timestamp_ms: Some(1_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 2,
                turn_id: None,
                item_id: "msg_1".into(),
                text: "| A | B |\n| - | - |\n| 1 | 2".into(),
                streaming: true,
                blocks: Vec::new(),
                timestamp_ms: Some(1_500),
            },
        ];
        let updated = vec![
            TimelineItemView::AssistantThinking {
                seq: 10,
                turn_id: None,
                item_id: "think_1".into(),
                text: "Scanning modules deeply".into(),
                timestamp_ms: Some(1_000),
            },
            TimelineItemView::AssistantMessage {
                turn_id: None,
                seq: 11,
                item_id: "msg_1".into(),
                text: "| A | B |\n| - | - |\n| 1 | 2 |\n\nMore trailing text...".into(),
                streaming: true,
                blocks: Vec::new(),
                timestamp_ms: Some(1_500),
            },
        ];

        let (turns_a, _, _, _) = process_timeline_for_stage(&initial, Some("/repo"));
        let (turns_b, _, _, _) = process_timeline_for_stage(&updated, Some("/repo"));
        assert_eq!(turns_a.len(), 1);
        assert_eq!(turns_b.len(), 1);
        assert_eq!(turns_a[0].key, turns_b[0].key);
        assert_eq!(turns_a[0].live_segments.len(), 2);
        assert_eq!(turns_b[0].live_segments.len(), 2);

        fn key_of(seg: &TurnLiveSegmentView) -> &str {
            match seg {
                TurnLiveSegmentView::StepGroup { key, .. } => key.as_str(),
                TurnLiveSegmentView::AssistantMessage { key, .. } => key.as_str(),
                TurnLiveSegmentView::AgentMessage { key, .. } => key.as_str(),
                TurnLiveSegmentView::Notice { key, .. } => key.as_str(),
                TurnLiveSegmentView::Compaction { key, .. } => key.as_str(),
                TurnLiveSegmentView::Wakeup { key, .. } => key.as_str(),
            }
        }
        assert_eq!(
            key_of(&turns_a[0].live_segments[0]),
            key_of(&turns_b[0].live_segments[0])
        );
        assert_eq!(
            key_of(&turns_a[0].live_segments[1]),
            key_of(&turns_b[0].live_segments[1])
        );
        assert_eq!(key_of(&turns_b[0].live_segments[1]), "msg-msg_1");
    }

    #[test]
    fn parse_legacy_bg_task_metadata_strictly_anchors_header() {
        let valid = "Created At: 2026-11-20T17:00:00+08:00\n\
Tool is running as a background task with task id: sess_abc/task-42.\n\
Task Description: Render video clip\n\
Task logs are available at: file:///tmp/orbit/bg-42.log.\n\
Log output:\n\
Task Description: spoofed description\n\
Log: file:///tmp/spoofed.log\n";
        let parsed = parse_legacy_bg_task_metadata(valid).expect("valid bg task header");
        assert_eq!(parsed.0, "sess_abc/task-42");
        assert_eq!(parsed.1.as_deref(), Some("Render video clip"));
        assert_eq!(parsed.2.as_deref(), Some("/tmp/orbit/bg-42.log"));

        // Reject completed tool outputs, read_file outputs, source code literals, and malformed IDs
        let negatives = [
            "Created At: 2026-11-20T17:00:00+08:00\nCompleted At: 2026-11-20T17:00:01+08:00\nTool is running as a background task with task id: sess_abc/task-1",
            "Showing lines 1-50 of antigravity.rs\nTool is running as a background task with task id: conv_1/task-716",
            "Command exited with code 0.\nTool is running as a background task with task id: sess_abc/task-2",
            "    \"Tool is running as a background task with task id: conv_1/task-716\"",
            "let marker = \"Tool is running as a background task with task id: conv_1/task-716\";",
            "Tool is running as a background task with task id: task-without-session",
            "Tool is running as a background task with task id: sess_abc/bad\"quote",
        ];
        for sample in negatives {
            assert!(
                parse_legacy_bg_task_metadata(sample).is_none(),
                "must reject false positive: {sample}"
            );
        }
    }

    #[test]
    fn derive_session_insights_separates_background_tasks_from_foreground_shells_and_subagents() {
        use chrono::Utc;
        use orbit_protocol::{AgentStatus, BackgroundTaskInfo, ProviderKind, SessionMode};

        let make_card = |agent_id: &str,
                         parent: Option<&str>,
                         running: bool,
                         status_label: &str,
                         archived: Option<&str>| AgentCardView {
            agent_id: agent_id.into(),
            workspace_id: "ws_1".into(),
            cwd: "/repo".into(),
            title: format!("Agent {agent_id}"),
            provider: ProviderKind::Antigravity,
            provider_label: "Antigravity".into(),
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            status: if running {
                AgentStatus::Running {
                    turn_id: "t_1".into(),
                }
            } else {
                AgentStatus::Idle
            },
            status_label: status_label.into(),
            is_running: running,
            is_foreground_running: running,
            is_background_waiting: false,
            supports_fast_mode: false,
            has_background_tasks: false,
            has_armed_timers: false,
            has_running_subagents: false,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            is_awaiting_permission: false,
            parent_agent_id: parent.map(ToOwned::to_owned),
            parent_host_id: None,
            profile_id: None,
            background: false,
            auto_archive: false,
            attention: orbit_protocol::AttentionState::None,
            archived_at_rfc3339: archived.map(ToOwned::to_owned),
            labels: HashMap::new(),
            latest_seq: 50,
            created_at_rfc3339: None,
            last_human_prompt_at_rfc3339: None,
            updated_at_rfc3339: "2026-11-20T00:00:00Z".into(),
            is_pinned: false,
            seen_seq: 0,
            read_seq: 0,
            is_unread: false,
            queued_prompts: Vec::new(),
            rejected_queue_ids: Vec::new(),
            handle: None,
            cluster_suggestion: None,
            worktree_branch: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
        };

        let mut items: Vec<TimelineItemView> = Vec::new();
        // 13 foreground running shell commands (reproducing the 14-item screenshot bug)
        for i in 1..=13 {
            items.push(make_tool(
                i,
                ToolCallStatus::Running,
                "Run shell",
                ToolCallDetail::Shell {
                    command: format!("grep -rn pattern_{i} src/"),
                    cwd: Some("/repo".into()),
                    exit_code: None,
                    output_preview: Some("Showing lines 1-10\nTool is running as a background task with task id: fake/task-1".into()),
                },
                Vec::new(),
                (i as i64) * 100,
            ));
        }

        // 1 genuine running background shell command (structured metadata)
        items.push(TimelineItemView::ToolCall {
            turn_id: None,
            seq: 20,
            call_id: "bg_shell_1".into(),
            status: ToolCallStatus::Running,
            summary_title: "Run shell".into(),
            detail: ToolCallDetail::Shell {
                command: "ffmpeg -i in.mp4 out.mp4".into(),
                cwd: Some("/repo/media".into()),
                exit_code: None,
                output_preview: Some("Encoding frame 120...".into()),
            },
            background_task: Some(BackgroundTaskInfo {
                task_id: Some("sess_1/task-99".into()),
                label: Some("Render demo video".into()),
                log_path: Some("/tmp/ffmpeg.log".into()),
            }),
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(2_000),
        });

        // Duplicate update for same task_id must deduplicate
        items.push(TimelineItemView::ToolCall {
            turn_id: None,
            seq: 21,
            call_id: "wake_tool_21".into(),
            status: ToolCallStatus::Running,
            summary_title: "Run shell".into(),
            detail: ToolCallDetail::Shell {
                command: "ffmpeg -i in.mp4 out.mp4".into(),
                cwd: Some("/repo/media".into()),
                exit_code: None,
                output_preview: Some("Encoding frame 240...".into()),
            },
            background_task: Some(BackgroundTaskInfo {
                task_id: Some("sess_1/task-99".into()),
                label: Some("Render demo video".into()),
                log_path: Some("/tmp/ffmpeg.log".into()),
            }),
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(2_100),
        });

        // 1 genuine running non-shell background tool (e.g., long-running video generation tool)
        items.push(TimelineItemView::ToolCall {
            seq: 22,
            turn_id: None,
            call_id: "bg_gen_1".into(),
            status: ToolCallStatus::Running,
            summary_title: "generate_video".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "generate_video".into(),
                arguments_json: "{\"prompt\":\"sunset\"}".into(),
            },
            background_task: Some(BackgroundTaskInfo {
                task_id: Some("sess_1/task-100".into()),
                label: Some("Generating sunset video".into()),
                log_path: None,
            }),
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(2_200),
        });

        // Completed background task must NOT remain in active background_tasks
        items.push(TimelineItemView::ToolCall {
            seq: 23,
            turn_id: None,
            call_id: "bg_done".into(),
            status: ToolCallStatus::Completed,
            summary_title: "Run shell".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo build".into(),
                cwd: Some("/repo".into()),
                exit_code: Some(0),
                output_preview: None,
            },
            background_task: Some(BackgroundTaskInfo {
                task_id: Some("sess_1/task-77".into()),
                label: Some("Old build".into()),
                log_path: None,
            }),
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(2_300),
        });

        // Running subagent belongs strictly in subagents, never in background_tasks
        items.push(make_tool(
            24,
            ToolCallStatus::Running,
            "Subagent",
            ToolCallDetail::Subagent {
                child_agent_id: None,
                role: "Code Reviewer".into(),
                prompt_preview: "Inspect PR diff".into(),
            },
            Vec::new(),
            2_400,
        ));

        let cur = make_card(
            "parent_1",
            None,
            true,
            "Waiting for 2 background tasks",
            None,
        );
        let host_agents = vec![
            cur.clone(),
            make_card("child_active", Some("parent_1"), true, "Running", None),
            make_card(
                "child_archived",
                Some("parent_1"),
                false,
                "Idle",
                Some("2026-11-20T01:00:00Z"),
            ),
        ];
        let provider_subs = vec![ProviderSubagentDescriptor {
            subagent_id: "ps_researcher".into(),
            parent_agent_id: "parent_1".into(),
            parent_subagent_id: None,
            title: "Native Researcher".into(),
            subtitle: Some("Scanning codebase".into()),
            model: None,
            status: ProviderSubagentStatus::Running,
            created_at: Utc::now(),
            updated_at: Utc::now(),
        }];

        let insights = derive_session_insights(
            &items,
            Some("/repo"),
            Some(&cur),
            &host_agents,
            &provider_subs,
        );

        assert_eq!(insights.background_tasks.len(), 2);
        assert_eq!(insights.background_tasks[0].title, "Render demo video");
        assert_eq!(
            insights.background_tasks[0].log_path.as_deref(),
            Some("/tmp/ffmpeg.log")
        );
        assert_eq!(
            insights.background_tasks[1].title,
            "Generating sunset video"
        );

        // Subagents: timeline subagent + active Orbit child + provider-native subagent (archived excluded)
        assert_eq!(insights.subagents.len(), 3);
        assert!(
            insights
                .subagents
                .iter()
                .any(|s| s.provider_subagent_id.as_deref() == Some("ps_researcher"))
        );
        assert!(
            insights
                .subagents
                .iter()
                .all(|s| s.child_agent_id.as_deref() != Some("child_archived"))
        );

        // Once the parent agent settles to Idle, active background_tasks clears cleanly
        let idle_cur = make_card("parent_1", None, false, "Idle", None);
        let idle_insights = derive_session_insights(
            &items,
            Some("/repo"),
            Some(&idle_cur),
            &host_agents,
            &provider_subs,
        );
        assert!(idle_insights.background_tasks.is_empty());
    }

    #[test]
    fn derive_session_insights_filters_legacy_manage_subagents_and_syncs_provider_subagents() {
        use chrono::Utc;
        use orbit_protocol::{AgentStatus, BackgroundTaskInfo, ProviderKind, SessionMode};

        let make_card = |agent_id: &str, running: bool, status_label: &str| AgentCardView {
            agent_id: agent_id.into(),
            workspace_id: "ws_1".into(),
            cwd: "/repo".into(),
            title: format!("Agent {agent_id}"),
            provider: ProviderKind::Antigravity,
            provider_label: "Antigravity".into(),
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            status: if running {
                AgentStatus::Running {
                    turn_id: "t_1".into(),
                }
            } else {
                AgentStatus::Idle
            },
            status_label: status_label.into(),
            is_running: running,
            is_foreground_running: running,
            is_background_waiting: false,
            supports_fast_mode: false,
            has_background_tasks: false,
            has_armed_timers: false,
            has_running_subagents: false,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            is_awaiting_permission: false,
            parent_agent_id: None,
            parent_host_id: None,
            profile_id: None,
            background: false,
            auto_archive: false,
            attention: orbit_protocol::AttentionState::None,
            archived_at_rfc3339: None,
            labels: HashMap::new(),
            latest_seq: 50,
            created_at_rfc3339: None,
            last_human_prompt_at_rfc3339: None,
            updated_at_rfc3339: "2026-11-20T00:00:00Z".into(),
            is_pinned: false,
            seen_seq: 0,
            read_seq: 0,
            is_unread: false,
            queued_prompts: Vec::new(),
            rejected_queue_ids: Vec::new(),
            handle: None,
            cluster_suggestion: None,
            worktree_branch: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
        };

        let items = vec![
            // A remote Orbit child can share a role with a provider-native child.
            make_tool(
                0,
                ToolCallStatus::Completed,
                "Run mcp_orbit_create_agent",
                ToolCallDetail::Subagent {
                    child_agent_id: Some("ag_remote".into()),
                    role: "AI Video Action Prompting Researcher".into(),
                    prompt_preview: String::new(),
                },
                Vec::new(),
                900,
            ),
            // Legacy misclassified `manage_subagents` entry (empty prompt, generic "subagent" role)
            TimelineItemView::ToolCall {
                seq: 1,
                turn_id: None,
                call_id: "call_manage".into(),
                status: ToolCallStatus::Completed,
                summary_title: "Run manage_subagents".into(),
                detail: ToolCallDetail::Subagent {
                    child_agent_id: None,
                    role: "subagent".into(),
                    prompt_preview: String::new(),
                },
                background_task: None,
                step_descriptor: None,
                diff_files: Vec::new(),
                timestamp_ms: Some(1_000),
            },
            // Antigravity `invoke_subagent` tool call returns Completed immediately while the
            // actual subagent runs asynchronously with a provider UUID.
            TimelineItemView::ToolCall {
                seq: 2,
                turn_id: None,
                call_id: "call_invoke_1".into(),
                status: ToolCallStatus::Completed,
                summary_title: "Run invoke_subagent".into(),
                detail: ToolCallDetail::Subagent {
                    child_agent_id: Some("conv-uuid-1111".into()),
                    role: "Action Cinema Directing Researcher".into(),
                    prompt_preview: "Research directing patterns".into(),
                },
                background_task: None,
                step_descriptor: None,
                diff_files: Vec::new(),
                timestamp_ms: Some(1_100),
            },
            // Legacy `invoke_subagent` entry without extracted conversationId (matches by title)
            TimelineItemView::ToolCall {
                seq: 3,
                turn_id: None,
                call_id: "call_invoke_2".into(),
                status: ToolCallStatus::Completed,
                summary_title: "Run invoke_subagent".into(),
                detail: ToolCallDetail::Subagent {
                    child_agent_id: None,
                    role: "AI Video Action Prompting Researcher".into(),
                    prompt_preview: "Audit video prompts".into(),
                },
                background_task: None,
                step_descriptor: None,
                diff_files: Vec::new(),
                timestamp_ms: Some(1_200),
            },
            // Background timer started on call_a and completed on call_b with same task_id
            TimelineItemView::ToolCall {
                seq: 4,
                turn_id: None,
                call_id: "call_timer_start".into(),
                status: ToolCallStatus::Running,
                summary_title: "Run schedule".into(),
                detail: ToolCallDetail::Generic {
                    tool_name: "Run schedule".into(),
                    arguments_json: "{}".into(),
                },
                background_task: Some(BackgroundTaskInfo {
                    task_id: Some("sess_x/task-46".into()),
                    label: Some("Timer: 8m".into()),
                    log_path: None,
                }),
                step_descriptor: None,
                diff_files: Vec::new(),
                timestamp_ms: Some(1_300),
            },
            TimelineItemView::ToolCall {
                seq: 5,
                turn_id: None,
                call_id: "call_timer_end".into(),
                status: ToolCallStatus::Completed,
                summary_title: "Run schedule".into(),
                detail: ToolCallDetail::Generic {
                    tool_name: "schedule".into(),
                    arguments_json: "{}".into(),
                },
                background_task: Some(BackgroundTaskInfo {
                    task_id: Some("sess_x/task-46".into()),
                    label: Some("Timer: 8m".into()),
                    log_path: None,
                }),
                step_descriptor: None,
                diff_files: Vec::new(),
                timestamp_ms: Some(1_400),
            },
        ];

        let cur = make_card("parent_1", true, "Running");
        let host_agents = vec![cur.clone()];
        let provider_subs = vec![
            ProviderSubagentDescriptor {
                subagent_id: "conv-uuid-1111".into(),
                parent_agent_id: "parent_1".into(),
                parent_subagent_id: None,
                title: "Action Cinema Directing Researcher".into(),
                subtitle: Some("Antigravity".into()),
                model: None,
                status: ProviderSubagentStatus::Running,
                created_at: Utc::now(),
                updated_at: Utc::now(),
            },
            ProviderSubagentDescriptor {
                subagent_id: "conv-uuid-2222".into(),
                parent_agent_id: "parent_1".into(),
                parent_subagent_id: None,
                title: "AI Video Action Prompting Researcher".into(),
                subtitle: Some("Antigravity".into()),
                model: None,
                status: ProviderSubagentStatus::Running,
                created_at: Utc::now(),
                updated_at: Utc::now(),
            },
        ];

        let insights = derive_session_insights(
            &items,
            Some("/repo"),
            Some(&cur),
            &host_agents,
            &provider_subs,
        );

        // Legacy `manage_subagents` placeholder excluded; both native subagents reconciled & Running
        assert_eq!(insights.subagents.len(), 3);
        let remote = insights
            .subagents
            .iter()
            .find(|sa| sa.child_agent_id.as_deref() == Some("ag_remote"));
        assert!(remote.is_some_and(|sa| sa.provider_subagent_id.is_none()));
        for sa in insights
            .subagents
            .iter()
            .filter(|sa| sa.child_agent_id.as_deref() != Some("ag_remote"))
        {
            assert_eq!(sa.status, ToolCallStatus::Running);
            assert!(
                sa.child_agent_id.is_none(),
                "provider UUID must not stay in child_agent_id"
            );
            assert!(sa.provider_subagent_id.is_some());
        }
        // Completed task_id cleared across different call_ids
        assert!(insights.background_tasks.is_empty());
    }

    #[test]
    fn derive_session_insights_preserves_failed_launch_over_stale_running_provider_subagent() {
        use chrono::Utc;

        let items = vec![make_tool(
            10,
            ToolCallStatus::Failed,
            "Run invoke_subagent",
            ToolCallDetail::Subagent {
                child_agent_id: Some("1d30b95b-2118-463a-aabb-e8cd72ba25da".into()),
                role: "Stage File Drop Unifier".into(),
                prompt_preview: "Upgrade stage file drop".into(),
            },
            Vec::new(),
            2_000,
        )];
        let stale_provider_subs = vec![ProviderSubagentDescriptor {
            subagent_id: "1d30b95b-2118-463a-aabb-e8cd72ba25da".into(),
            parent_agent_id: "ag_parent".into(),
            parent_subagent_id: None,
            title: "Stage File Drop Unifier".into(),
            subtitle: Some("Upgrade stage file drop".into()),
            model: None,
            status: ProviderSubagentStatus::Running,
            created_at: Utc::now(),
            updated_at: Utc::now(),
        }];

        let insights =
            derive_session_insights(&items, Some("/repo"), None, &[], &stale_provider_subs);
        assert_eq!(insights.subagents.len(), 1);
        assert_eq!(insights.subagents[0].status, ToolCallStatus::Failed);
        assert_eq!(
            insights.subagents[0].provider_subagent_id.as_deref(),
            Some("1d30b95b-2118-463a-aabb-e8cd72ba25da")
        );
    }

    #[test]
    fn background_waiting_keeps_tasks_visible_when_foreground_is_idle() {
        use orbit_protocol::{AgentStatus, BackgroundTaskInfo, ProviderKind, SessionMode};

        let cur = AgentCardView {
            agent_id: "ag_bg".into(),
            workspace_id: "ws_1".into(),
            cwd: "/repo".into(),
            title: "Dev Server".into(),
            provider: ProviderKind::Antigravity,
            provider_label: "Antigravity".into(),
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            status: AgentStatus::AutonomousWakeup {
                turn_id: "bgwait_1".into(),
                source: "waiting:1 background task".into(),
            },
            status_label: "1 background task".into(),
            is_running: false,
            is_foreground_running: false,
            is_background_waiting: true,
            supports_fast_mode: false,
            has_background_tasks: true,
            has_armed_timers: false,
            has_running_subagents: false,
            has_pending_async_work: true,
            waiting_on: None,
            foreground_started_at_ms: None,
            is_awaiting_permission: false,
            parent_agent_id: None,
            parent_host_id: None,
            profile_id: None,
            background: false,
            auto_archive: false,
            attention: orbit_protocol::AttentionState::Finished,
            archived_at_rfc3339: None,
            labels: HashMap::new(),
            latest_seq: 12,
            created_at_rfc3339: None,
            last_human_prompt_at_rfc3339: None,
            updated_at_rfc3339: "2026-11-20T00:00:00Z".into(),
            is_pinned: false,
            seen_seq: 10,
            read_seq: 10,
            is_unread: true,
            queued_prompts: Vec::new(),
            rejected_queue_ids: Vec::new(),
            handle: None,
            cluster_suggestion: None,
            worktree_branch: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
        };

        let items = vec![TimelineItemView::ToolCall {
            seq: 11,
            turn_id: None,
            call_id: "call_tauri_dev".into(),
            status: ToolCallStatus::Running,
            summary_title: "Run shell".into(),
            detail: ToolCallDetail::Shell {
                command: "cd apps/desktop && npm run tauri dev".into(),
                cwd: Some("/repo".into()),
                exit_code: None,
                output_preview: Some("running in background".into()),
            },
            background_task: Some(BackgroundTaskInfo {
                task_id: Some("conv/task-308".into()),
                label: Some("cd apps/desktop && npm run tauri dev".into()),
                log_path: Some("/tmp/task-308.txt".into()),
            }),
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(1_000),
        }];

        let insights = derive_session_insights(&items, Some("/repo"), Some(&cur), &[], &[]);
        assert_eq!(insights.background_tasks.len(), 1);
        assert_eq!(insights.background_tasks[0].title, "Run dev server");

        // Running background tasks must also stay visible while the agent pauses at AwaitingPermission.
        let mut gated = cur.clone();
        gated.status = AgentStatus::AwaitingPermission {
            turn_id: "t_gate".into(),
            request_id: "perm_1".into(),
        };
        gated.is_running = false;
        gated.has_background_tasks = false;
        gated.is_awaiting_permission = true;
        let gated_insights = derive_session_insights(&items, Some("/repo"), Some(&gated), &[], &[]);
        assert_eq!(gated_insights.background_tasks.len(), 1);
        assert_eq!(gated_insights.background_tasks[0].title, "Run dev server");
        assert_eq!(
            insights.background_tasks[0].command.as_deref(),
            Some("cd apps/desktop && npm run tauri dev")
        );
        assert_ne!(
            insights.background_tasks[0].subtitle,
            insights.background_tasks[0].title
        );
        assert_eq!(
            insights.background_tasks[0].log_path.as_deref(),
            Some("/tmp/task-308.txt")
        );

        // Fallback wakeup task also surfaces when no structured ToolCall item is present
        let fallback_insights = derive_session_insights(&[], Some("/repo"), Some(&cur), &[], &[]);
        assert_eq!(fallback_insights.background_tasks.len(), 1);
        assert_eq!(
            fallback_insights.background_tasks[0].kind,
            SessionBackgroundTaskKind::Wakeup
        );
    }

    #[test]
    fn intermediate_agent_message_callbacks_stay_inline_without_splitting_turn() {
        let items = vec![
            TimelineItemView::UserPrompt {
                seq: 1,
                turn_id: None,
                message_id: "u_1".into(),
                text: "Run parallel tracks and merge".into(),
                display_text: "Run parallel tracks and merge".into(),
                slash_directive: None,
                badges: Vec::new(),
                inferred_badges: Vec::new(),
                blocks: Vec::new(),
                timestamp_ms: Some(1_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 2,
                turn_id: None,
                item_id: "a_1".into(),
                text: "Launching reviewer subagent now.".into(),
                streaming: false,
                blocks: Vec::new(),
                timestamp_ms: Some(2_000),
            },
            make_tool(
                3,
                ToolCallStatus::Completed,
                "Subagent",
                ToolCallDetail::Subagent {
                    child_agent_id: Some("child_rev".into()),
                    role: "Reviewer".into(),
                    prompt_preview: "Audit diff".into(),
                },
                Vec::new(),
                2_500,
            ),
            TimelineItemView::AgentMessage {
                turn_id: None,
                seq: 4,
                message_id: "am_fin_1".into(),
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some("child_rev".into()),
                source_host_id: None,
                source_title: Some("Reviewer".into()),
                event: Some("finished".into()),
                display_source_agent_id: None,
                display_source_host_id: None,
                display_source_title: None,
                display_event: None,
                text: "Subagent finished with 0 blockers.".into(),
                permission_context: None,
                delivery_status: None,
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: None,
                dispatched_at_ms: None,
                settled_at_ms: None,
                visibility: AgentMessageVisibility::Hidden,
                clean_text: Some("Subagent finished with 0 blockers.".into()),
                blocks: Vec::new(),
                timestamp_ms: Some(5_000),
            },
            TimelineItemView::AgentMessage {
                turn_id: None,
                seq: 5,
                message_id: "am_hb_1".into(),
                kind: AgentMessageKind::Heartbeat,
                source_agent_id: None,
                source_host_id: None,
                source_title: Some("Heartbeat".into()),
                event: Some("heartbeat".into()),
                display_source_agent_id: None,
                display_source_host_id: None,
                display_source_title: None,
                display_event: None,
                text: "Still verifying CI".into(),
                permission_context: None,
                delivery_status: None,
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: None,
                dispatched_at_ms: None,
                settled_at_ms: None,
                visibility: AgentMessageVisibility::InlineCard,
                clean_text: Some("Still verifying CI".into()),
                blocks: Vec::new(),
                timestamp_ms: Some(6_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 6,
                turn_id: None,
                item_id: "a_2".into(),
                text: "All tracks merged cleanly!".into(),
                streaming: false,
                blocks: Vec::new(),
                timestamp_ms: Some(7_000),
            },
            // Standalone DirectMessage from a peer still starts a new turn
            TimelineItemView::AgentMessage {
                turn_id: None,
                seq: 7,
                message_id: "am_dm_1".into(),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("peer_backend".into()),
                source_host_id: None,
                source_title: Some("backend".into()),
                event: None,
                display_source_agent_id: None,
                display_source_host_id: None,
                display_source_title: None,
                display_event: None,
                text: "API contract updated".into(),
                permission_context: None,
                delivery_status: None,
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: None,
                dispatched_at_ms: None,
                settled_at_ms: None,
                visibility: AgentMessageVisibility::DirectPromptBubble,
                clean_text: Some("API contract updated".into()),
                blocks: Vec::new(),
                timestamp_ms: Some(9_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 8,
                turn_id: None,
                item_id: "a_3".into(),
                text: "Acknowledged peer update.".into(),
                streaming: false,
                blocks: Vec::new(),
                timestamp_ms: Some(10_000),
            },
        ];

        let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
        assert_eq!(
            turns.len(),
            2,
            "FinishNotification & Heartbeat must stay inline while DirectMessage opens a new turn"
        );

        let pa_sliced =
            process_timeline_turns_slice_with_options(&items, 0, 0, Some("/repo"), true);
        assert_eq!(
            pa_sliced.turns.len(),
            3,
            "Personal Agent must split FinishNotification after a settled turn into its own independent report turn"
        );
        assert!(pa_sliced.turns[1].user_prompt.is_none());
        assert!(matches!(
            &pa_sliced.turns[1].agent_message,
            Some(TimelineItemView::AgentMessage {
                kind: AgentMessageKind::FinishNotification,
                message_id,
                ..
            }) if message_id == "am_fin_1"
        ));

        let t0 = &turns[0];
        assert!(t0.user_prompt.is_some());
        assert!(t0.agent_message.is_none());
        assert_eq!(t0.live_segments.len(), 5);
        assert!(matches!(
            &t0.live_segments[0],
            TurnLiveSegmentView::AssistantMessage { key, .. } if key == "msg-a_1"
        ));
        assert!(matches!(
            &t0.live_segments[1],
            TurnLiveSegmentView::StepGroup {
                has_following_content: true,
                ..
            }
        ));
        assert!(matches!(
            &t0.live_segments[2],
            TurnLiveSegmentView::AgentMessage { key, item: TimelineItemView::AgentMessage { kind: AgentMessageKind::FinishNotification, .. } }
                if key == "am-am_fin_1"
        ));
        assert!(matches!(
            &t0.live_segments[3],
            TurnLiveSegmentView::AgentMessage { key, item: TimelineItemView::AgentMessage { kind: AgentMessageKind::Heartbeat, .. } }
                if key == "am-am_hb_1"
        ));
        assert!(matches!(
            &t0.live_segments[4],
            TurnLiveSegmentView::AssistantMessage { key, .. } if key == "msg-a_2"
        ));
        assert!(matches!(
            &t0.terminal_reply,
            Some(TimelineItemView::AssistantMessage { item_id, .. }) if item_id == "a_2"
        ));
        assert!(matches!(
            &t0.last_assistant_reply,
            Some(TimelineItemView::AssistantMessage { item_id, .. }) if item_id == "a_2"
        ));
        assert!(
            t0.folded_steps
                .iter()
                .all(|it| !matches!(it, TimelineItemView::AgentMessage { .. })),
            "AgentMessage milestones should not pollute folded_steps"
        );

        // Turn 2 opened by standalone DirectMessage
        let t1 = &turns[1];
        assert!(t1.user_prompt.is_none());
        assert!(matches!(
            &t1.agent_message,
            Some(TimelineItemView::AgentMessage {
                kind: AgentMessageKind::DirectMessage,
                ..
            })
        ));
        assert_eq!(t1.live_segments.len(), 1);

        // When no turn is open yet, a leading FinishNotification still opens a turn cleanly
        let leading_only = vec![items[3].clone(), items[5].clone()];
        let (leading_turns, _, _, _) = process_timeline_for_stage(&leading_only, Some("/repo"));
        assert_eq!(leading_turns.len(), 1);
        assert!(leading_turns[0].agent_message.is_some());

        // A DirectMessage queued while an active turn is still in flight stays inline inside
        // that turn (preserving `latest_activity_ms` / `latest_visible_progress_ms` tracking).
        let mid_turn_queued_dm = vec![
            items[0].clone(),
            TimelineItemView::AssistantThinking {
                seq: 2,
                turn_id: None,
                item_id: "th_mid".into(),
                text: "still thinking".into(),
                timestamp_ms: Some(2_500),
            },
            TimelineItemView::AgentMessage {
                turn_id: None,
                seq: 3,
                message_id: "am_dm_queued".into(),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("peer_backend".into()),
                source_host_id: None,
                source_title: Some("backend".into()),
                event: None,
                display_source_agent_id: None,
                display_source_host_id: None,
                display_source_title: None,
                display_event: None,
                text: "Queued mid-turn ping".into(),
                permission_context: None,
                delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: Some("turn_dm".into()),
                blocking_turn_id: Some("turn_u1".into()),
                queued_at_ms: Some(3_000),
                dispatched_at_ms: None,
                settled_at_ms: None,
                visibility: AgentMessageVisibility::DirectPromptBubble,
                clean_text: Some("Queued mid-turn ping".into()),
                blocks: Vec::new(),
                timestamp_ms: Some(3_000),
            },
        ];
        let (mid_turns, _, _, _) = process_timeline_for_stage(&mid_turn_queued_dm, Some("/repo"));
        assert_eq!(mid_turns.len(), 1);
        assert!(mid_turns[0].agent_message.is_none());
        assert_eq!(mid_turns[0].latest_visible_progress_ms, Some(1_000));
        assert_eq!(mid_turns[0].latest_activity_ms, Some(3_000));
    }

    #[test]
    fn summarize_background_task_title_and_subagent_fallback_are_deterministic() {
        assert_eq!(
            summarize_background_task_title(
                None,
                Some("sleep 10 && gh pr checks 37 --watch --interval 30"),
                "Run shell"
            ),
            "Watch PR #37 CI"
        );
        assert_eq!(
            summarize_background_task_title(
                Some("sleep 10 && gh pr checks 37 --watch --interval 30"),
                Some("sleep 10 && gh pr checks 37 --watch --interval 30"),
                "Run shell"
            ),
            "Watch PR #37 CI"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("gh pr checks 42"), "Run shell"),
            "Check PR #42 CI"
        );
        assert_eq!(
            summarize_background_task_title(
                None,
                Some("gh pr checks 42 2>&1 | tail -n 20"),
                "Run shell"
            ),
            "Check PR #42 CI"
        );
        assert_eq!(
            summarize_background_task_title(
                None,
                Some("gh pr checks 42 >/tmp/ci.log"),
                "Run shell"
            ),
            "Check PR #42 CI"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("gh run watch 998123"), "Run shell"),
            "Watch GitHub Actions"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("gh pr create --fill"), "Run shell"),
            "Create pull request"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("gh pr merge 37 --squash"), "Run shell"),
            "Merge pull request"
        );
        assert_eq!(
            summarize_background_task_title(
                None,
                Some("cd /repo && RUST_LOG=info cargo test -p orbit-client-core"),
                "Run shell"
            ),
            "Run Rust tests (orbit-client-core)"
        );
        assert_eq!(
            summarize_background_task_title(
                None,
                Some("set -e && cargo clippy -p orbit-daemon --all-targets"),
                "Run shell"
            ),
            "Lint Rust (orbit-daemon)"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("cargo tauri build"), "Run shell"),
            "Build Desktop app"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("cargo build --release"), "Run shell"),
            "Build Rust"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("pnpm test --run"), "Run shell"),
            "Run frontend tests"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("node --test foo.test.mjs"), "Run shell"),
            "Run frontend tests"
        );
        assert_eq!(
            summarize_background_task_title(
                None,
                Some("cd apps/desktop && npx tsc --noEmit"),
                "Run shell"
            ),
            "Typecheck frontend"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("npm run build"), "Run shell"),
            "Build frontend"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("next dev -p 3000"), "Run shell"),
            "Run dev server"
        );
        assert_eq!(
            summarize_background_task_title(
                None,
                Some("cargo run -p orbit-cli -- doctor"),
                "Run shell"
            ),
            "Run local app"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("git push origin main"), "Run shell"),
            "Sync Git remote"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("pytest -q tests/"), "Run shell"),
            "Run Python tests"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("python3 scripts/sync.py"), "Run shell"),
            "Run Python script"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("go test ./..."), "Run shell"),
            "Run Go tests"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("go build ./cmd/app"), "Run shell"),
            "Build Go project"
        );
        assert_eq!(
            summarize_background_task_title(
                None,
                Some("xcodebuild -scheme Orbit build"),
                "Run shell"
            ),
            "Build iOS / macOS app"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("./gradlew assembleRelease"), "Run shell"),
            "Build Android app"
        );
        assert_eq!(
            summarize_background_task_title(None, Some("docker compose up -d"), "Run shell"),
            "Run container task"
        );
        assert_eq!(
            summarize_background_task_title(
                None,
                Some("kubectl apply -f deploy.yaml"),
                "Run shell"
            ),
            "Run Kubernetes task"
        );
        assert_eq!(
            summarize_background_task_title(
                Some(
                    "Timer: 5m, Prompt: Check long running deploy across staging and prod clusters"
                ),
                None,
                "schedule"
            ),
            "Timer · 5m"
        );
        assert_eq!(
            summarize_background_task_title(Some("Timer: 5m, Prompt: Check CI"), None, "schedule"),
            "Timer · 5m · Check CI"
        );
        assert_eq!(
            summarize_background_task_title(
                Some("Cron: */5 * * * *, Prompt: Poll health"),
                None,
                "schedule"
            ),
            "Scheduled task"
        );
        assert_eq!(
            summarize_background_task_title(
                Some("Render demo video"),
                Some("ffmpeg -i in.mp4 out.mp4"),
                "Run shell"
            ),
            "Render demo video"
        );
        assert_eq!(
            summarize_background_task_title(
                None,
                Some("TMPDIR=/tmp sleep 5 && cd /repo && custom-indexer --reindex"),
                "Run shell"
            ),
            "custom-indexer --reindex"
        );

        // Generic subagent role derives concise title from prompt_preview
        let items = vec![make_tool(
            1,
            ToolCallStatus::Running,
            "Subagent",
            ToolCallDetail::Subagent {
                child_agent_id: None,
                role: "Subagent".into(),
                prompt_preview:
                    "## Audit OAuth token refresh edge cases across mobile and desktop\nSecond line"
                        .into(),
            },
            Vec::new(),
            1_000,
        )];
        let insights = derive_session_insights(&items, Some("/repo"), None, &[], &[]);
        assert_eq!(insights.subagents.len(), 1);
        assert_ne!(insights.subagents[0].role, "Subagent");
        assert!(
            insights.subagents[0]
                .role
                .starts_with("Audit OAuth token refresh")
        );
        assert!(insights.subagents[0].role.chars().count() <= 36);
    }

    #[test]
    fn derive_session_insights_extracts_pull_requests_and_links_without_duplicates() {
        let items = vec![
            TimelineItemView::UserPrompt {
                seq: 1,
                turn_id: None,
                message_id: "u1".into(),
                text: "Please check https://github.com/danielgaoyy/orbit/pull/43/files and https://docs.rs/tokio/latest/tokio/".into(),
                display_text: "Please check https://github.com/danielgaoyy/orbit/pull/43/files and https://docs.rs/tokio/latest/tokio/".into(),
                slash_directive: None,
                badges: Vec::new(),
                inferred_badges: Vec::new(),
                blocks: Vec::new(),
                timestamp_ms: Some(1_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 2,
                turn_id: None,
                item_id: "a1".into(),
                text: "Merged [Fix Sidebar Status](https://github.com/danielgaoyy/orbit/pull/43), dev server is at http://localhost:5173/, also see [GitLab MR](https://gitlab.com/acme/platform/core/-/merge_requests/18) and [Rust Book](https://doc.rust-lang.org/book/). Ignored: https://example.com/foo, https://cdn.site.dev/img.png, `https://inline-code.dev/secret` and:\n```ts\nconst api = \"https://code-fence.dev/ignored\";\n```".into(),
                blocks: Vec::new(),
                streaming: false,
                timestamp_ms: Some(2_000),
            },
            make_tool(
                3,
                ToolCallStatus::Completed,
                "gh pr create",
                ToolCallDetail::Shell {
                    command: "gh pr create".into(),
                    cwd: Some("/repo".into()),
                    output_preview: Some(
                        "origin https://github.com/danielgaoyy/orbit.git\nhttps://registry.npmjs.org/vite\nhttps://github.com/danielgaoyy/orbit/pull/44\n"
                            .into(),
                    ),
                    exit_code: Some(0),
                },
                Vec::new(),
                3_000,
            ),
        ];

        let insights = derive_session_insights(&items, Some("/repo"), None, &[], &[]);
        assert_eq!(insights.detected_local_urls, vec!["http://localhost:5173/"]);

        assert_eq!(insights.pull_requests.len(), 3);
        assert_eq!(insights.pull_requests[0].number, 44);
        assert_eq!(insights.pull_requests[0].repo, "danielgaoyy/orbit");
        assert_eq!(
            insights.pull_requests[0].url,
            "https://github.com/danielgaoyy/orbit/pull/44"
        );
        // PR #43 canonicalized from `/files` and enriched with Markdown title
        let pr43 = insights
            .pull_requests
            .iter()
            .find(|pr| pr.number == 43)
            .expect("PR #43 should be extracted");
        assert_eq!(pr43.url, "https://github.com/danielgaoyy/orbit/pull/43");
        assert_eq!(pr43.title.as_deref(), Some("Fix Sidebar Status"));

        let mr18 = insights
            .pull_requests
            .iter()
            .find(|pr| pr.number == 18)
            .expect("GitLab MR !18 should be extracted");
        assert_eq!(mr18.repo, "platform/core");

        // External links exclude PRs, localhost, example.com, and static image assets
        assert_eq!(insights.detected_links.len(), 2);
        assert!(
            insights
                .detected_links
                .iter()
                .any(|l| l.label == "Rust Book")
        );
        assert!(insights.detected_links.iter().any(|l| l.host == "docs.rs"));
    }

    #[test]
    fn turn_progress_timestamps_distinguish_thinking_stall_from_visible_progress_and_silence() {
        let opener = TimelineItemView::UserPrompt {
            seq: 1,
            turn_id: None,
            message_id: "u1".into(),
            text: "Do the thing".into(),
            display_text: "Do the thing".into(),
            slash_directive: None,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(1_000),
        };
        // 1. Complete silence: only opener -> latest_activity_ms == latest_visible_progress_ms == 1_000
        let (silent_turns, _, _, _) =
            process_timeline_for_stage(std::slice::from_ref(&opener), Some("/repo"));
        assert_eq!(silent_turns[0].latest_activity_ms, Some(1_000));
        assert_eq!(silent_turns[0].latest_visible_progress_ms, Some(1_000));

        // 2. Thinking-only updates advance latest_activity_ms, NOT latest_visible_progress_ms
        let thinking = TimelineItemView::AssistantThinking {
            turn_id: None,
            seq: 2,
            item_id: "th_1".into(),
            text: "Analyzing options continuously...".into(),
            timestamp_ms: Some(65_000),
        };
        let (thinking_turns, _, _, _) =
            process_timeline_for_stage(&[opener.clone(), thinking.clone()], Some("/repo"));
        assert_eq!(thinking_turns[0].latest_activity_ms, Some(65_000));
        assert_eq!(thinking_turns[0].latest_visible_progress_ms, Some(1_000));
        assert!(
            thinking_turns[0].latest_visible_progress_ms < thinking_turns[0].latest_activity_ms,
            "continuous thinking without tool/reply progress must keep visible_progress behind activity"
        );

        // 3. Emitting a ToolCall or AssistantMessage advances latest_visible_progress_ms
        let tool = make_tool(
            3,
            ToolCallStatus::Completed,
            "check",
            ToolCallDetail::Shell {
                command: "echo ok".into(),
                cwd: Some("/repo".into()),
                exit_code: Some(0),
                output_preview: Some("ok".into()),
            },
            Vec::new(),
            70_000,
        );
        let (progressed_turns, _, _, _) =
            process_timeline_for_stage(&[opener, thinking, tool], Some("/repo"));
        assert_eq!(progressed_turns[0].latest_activity_ms, Some(70_000));
        assert_eq!(progressed_turns[0].latest_visible_progress_ms, Some(70_000));
    }

    #[test]
    fn collects_pending_plan_approval_strictly_from_typed_payload() {
        let typed_exit = TimelineItemView::PermissionRequest {
            seq: 10,
            turn_id: None,
            request_id: "clp_plan_typed".into(),
            title: "Migration Plan".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: r##"{"plan":"# Migration Plan\n\n1. Schema\n2. Rollout"}"##.into(),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            resolved_decision: None,
            guardian_assessment: None,
            plan_approval: Some(orbit_protocol::PlanApprovalPayload {
                plan_markdown: "# Migration Plan\n\n1. Schema\n2. Rollout".into(),
                plan_title: Some("Migration Plan".into()),
                plan_file_path: Some("/repo/implementation_plan.md".into()),
                summary: Some("Review schema changes".into()),
                plan_file_backed: true,
                allowed_prompts: vec!["Bash: cargo test".into()],
                source: Some("exit_plan_mode".into()),
            }),
            diff_files: Vec::new(),
            timestamp_ms: Some(12_000),
        };
        let (perms, _, pending_plan, _, _) = collect_stage_auxiliary_state(
            std::slice::from_ref(&typed_exit),
            Some("/repo"),
            None,
            &[],
            &[],
        );
        assert_eq!(perms.len(), 1);
        let plan = pending_plan.expect("expected pending plan approval from typed payload");
        assert_eq!(plan.request_id, "clp_plan_typed");
        assert_eq!(plan.plan_title.as_deref(), Some("Migration Plan"));
        assert_eq!(plan.summary.as_deref(), Some("Review schema changes"));
        assert!(!plan.blocks.is_empty());

        // Untyped raw permission without `plan_approval` must NOT be synthesized heuristically
        let untyped = TimelineItemView::PermissionRequest {
            seq: 11,
            turn_id: None,
            request_id: "clp_untyped".into(),
            title: "Claude wants to use ExitPlanMode".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: r##"{"plan":"# Raw"}"##.into(),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            resolved_decision: None,
            guardian_assessment: None,
            plan_approval: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(12_500),
        };
        let (_, _, untyped_plan, _, _) =
            collect_stage_auxiliary_state(&[untyped], Some("/repo"), None, &[], &[]);
        assert!(untyped_plan.is_none());

        // Once resolved, pending_plan_approval clears cleanly
        let resolved_exit = TimelineItemView::PermissionRequest {
            seq: 10,
            turn_id: None,
            request_id: "clp_plan_typed".into(),
            title: "Migration Plan".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: "{}".into(),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            resolved_decision: Some("approve_and_build".into()),
            guardian_assessment: None,
            plan_approval: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(12_000),
        };
        let (perms_after, _, pending_plan_after, _, _) =
            collect_stage_auxiliary_state(&[resolved_exit], Some("/repo"), None, &[], &[]);
        assert!(perms_after.is_empty());
        assert!(pending_plan_after.is_none());
    }

    #[test]
    fn live_compaction_notice_projects_as_live_then_yields_to_completed_boundary() {
        let prompt = TimelineItemView::UserPrompt {
            seq: 1,
            turn_id: None,
            message_id: "m1".into(),
            text: "Continue refactoring".into(),
            display_text: "Continue refactoring".into(),
            slash_directive: None,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(1_000),
        };
        let live_notice = TimelineItemView::Notice {
            seq: 2,
            turn_id: None,
            level: "compaction_live".into(),
            message: "Compacting context…".into(),
            retry: None,
            timestamp_ms: Some(2_000),
        };
        let completed_notice = TimelineItemView::Notice {
            seq: 3,
            turn_id: None,
            level: "compaction".into(),
            message: "Context compacted automatically (from 142k tokens)".into(),
            retry: None,
            timestamp_ms: Some(5_000),
        };
        let dup_completed = TimelineItemView::Notice {
            seq: 4,
            turn_id: None,
            level: "compaction".into(),
            message: "Context compacted automatically (from 142k tokens)".into(),
            retry: None,
            timestamp_ms: Some(5_050),
        };

        // 1. While compaction is running, live segment uses `compact-live-*` and `compactions` stays empty
        let (turns_live, _, _, _) =
            process_timeline_for_stage(&[prompt.clone(), live_notice.clone()], Some("/repo"));
        let t_live = &turns_live[0];
        assert!(t_live.compactions.is_empty());
        assert!(matches!(
            t_live.live_segments.as_slice(),
            [TurnLiveSegmentView::Compaction { key, .. }] if key == "compact-live-2"
        ));

        // 2. Once completed compaction arrives, superseded live notice disappears and duplicates collapse
        let (turns_done, _, _, _) = process_timeline_for_stage(
            &[prompt, live_notice, completed_notice, dup_completed],
            Some("/repo"),
        );
        let t_done = &turns_done[0];
        assert_eq!(t_done.compactions.len(), 1);
        assert_eq!(
            t_done.compactions[0].label,
            "Context compacted automatically (from 142k tokens)"
        );
        assert_eq!(t_done.live_segments.len(), 1);
        assert!(matches!(
            t_done.live_segments.as_slice(),
            [TurnLiveSegmentView::Compaction { key, label }]
                if key == "compact-3" && label == "Context compacted automatically (from 142k tokens)"
        ));
    }

    #[test]
    fn manual_compact_turn_normalizes_auto_compaction_label_and_preserves_tokens() {
        let manual_prompt = TimelineItemView::UserPrompt {
            seq: 10,
            turn_id: None,
            message_id: "m10".into(),
            text: "/compact".into(),
            display_text: String::new(),
            slash_directive: Some("/compact".into()),
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(10_000),
        };
        let legacy_auto_notice = TimelineItemView::Notice {
            seq: 11,
            turn_id: None,
            level: "info".into(),
            message: "Context compacted automatically (from 367k tokens)".into(),
            retry: None,
            timestamp_ms: Some(12_000),
        };
        let (turns, _, _, _) =
            process_timeline_for_stage(&[manual_prompt, legacy_auto_notice], Some("/repo"));
        let t = &turns[0];
        assert!(t.is_compaction_command);
        assert_eq!(t.compactions.len(), 1);
        assert_eq!(
            t.compactions[0].label,
            "Context compacted (from 367k tokens)"
        );
        assert!(matches!(
            t.live_segments.as_slice(),
            [TurnLiveSegmentView::Compaction { key, label }]
                if key == "compact-11" && label == "Context compacted (from 367k tokens)"
        ));
    }

    #[test]
    fn finalize_turn_skips_trailing_empty_finalized_assistant_message() {
        let prompt = TimelineItemView::UserPrompt {
            seq: 1,
            turn_id: None,
            message_id: "u1".into(),
            text: "Investigate folding".into(),
            display_text: "Investigate folding".into(),
            slash_directive: None,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(1_000),
        };
        let tool = TimelineItemView::ToolCall {
            seq: 2,
            turn_id: None,
            call_id: "c1".into(),
            summary_title: "Read stage.rs".into(),
            status: ToolCallStatus::Completed,
            detail: ToolCallDetail::FileRead {
                path: "/repo/stage.rs".into(),
                start_line: None,
                end_line: None,
            },
            diff_files: Vec::new(),
            background_task: None,
            step_descriptor: None,
            timestamp_ms: Some(2_000),
        };
        let real_reply = TimelineItemView::AssistantMessage {
            seq: 3,
            turn_id: None,
            item_id: "m1".into(),
            text: "Here are the root causes.".into(),
            blocks: Vec::new(),
            streaming: false,
            timestamp_ms: Some(3_000),
        };
        let empty_trailing = TimelineItemView::AssistantMessage {
            seq: 4,
            turn_id: None,
            item_id: "m2".into(),
            text: "   \n\t  ".into(),
            blocks: Vec::new(),
            streaming: false,
            timestamp_ms: Some(4_000),
        };

        let (turns, _, _, _) =
            process_timeline_for_stage(&[prompt, tool, real_reply, empty_trailing], Some("/repo"));
        assert_eq!(turns.len(), 1);
        let t = &turns[0];
        assert!(matches!(
            t.terminal_reply,
            Some(TimelineItemView::AssistantMessage { ref item_id, ref text, .. })
                if item_id == "m1" && text == "Here are the root causes."
        ));
        assert_eq!(t.folded_steps.len(), 1);
        assert!(matches!(
            t.folded_steps.first(),
            Some(TimelineItemView::ToolCall { call_id, .. }) if call_id == "c1"
        ));
        assert_eq!(t.live_segments.len(), 2);
        assert!(matches!(
            t.live_segments.last(),
            Some(TurnLiveSegmentView::AssistantMessage {
                item: TimelineItemView::AssistantMessage { item_id, .. },
                ..
            }) if item_id == "m1"
        ));
    }

    #[test]
    fn idle_queued_direct_message_opens_new_turn_and_populates_outline_without_protocol_noise() {
        let items = vec![
            TimelineItemView::UserPrompt {
                seq: 1,
                turn_id: None,
                message_id: "u1".into(),
                text: "First task".into(),
                display_text: "First task".into(),
                slash_directive: None,
                badges: Vec::new(),
                inferred_badges: Vec::new(),
                blocks: Vec::new(),
                timestamp_ms: Some(1_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 2,
                turn_id: None,
                item_id: "a1".into(),
                text: "First task complete.".into(),
                blocks: Vec::new(),
                streaming: false,
                timestamp_ms: Some(2_000),
            },
            TimelineItemView::AgentMessage {
                turn_id: None,
                seq: 3,
                message_id: "am_follow".into(),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_router".into()),
                source_host_id: Some("host_a".into()),
                source_title: Some("Personal Router".into()),
                event: None,
                display_source_agent_id: None,
                display_source_host_id: None,
                display_source_title: None,
                display_event: None,
                text: "<orbit-system version=\"1\" kind=\"agent-message\" source-agent-id=\"ag_router\">\nRun phase 2 verification\n</orbit-system>".into(),
                permission_context: None,
                delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: Some("turn_2".into()),
                blocking_turn_id: None,
                queued_at_ms: Some(3_000),
                dispatched_at_ms: None,
                settled_at_ms: None,
                visibility: AgentMessageVisibility::DirectPromptBubble,
                clean_text: Some("Run phase 2 verification".into()),
                blocks: Vec::new(),
                timestamp_ms: Some(3_000),
            },
            TimelineItemView::AgentMessage {
                turn_id: None,
                seq: 4,
                message_id: "am_noise".into(),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_router".into()),
                source_host_id: Some("host_a".into()),
                source_title: Some("Personal Router".into()),
                event: None,
                display_source_agent_id: None,
                display_source_host_id: None,
                display_source_title: None,
                display_event: None,
                text: "<orbit-fleet-delta rev=\"2\">\n- w1 idle\n</orbit-fleet-delta>".into(),
                permission_context: None,
                delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Settled),
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: None,
                dispatched_at_ms: None,
                settled_at_ms: None,
                visibility: AgentMessageVisibility::Hidden,
                clean_text: None,
                blocks: Vec::new(),
                timestamp_ms: Some(4_000),
            },
        ];

        let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
        assert!(turns.len() >= 2);
        assert!(matches!(
            &turns[1].agent_message,
            Some(TimelineItemView::AgentMessage { message_id, .. }) if message_id == "am_follow"
        ));

        let insights = derive_session_insights(&items, None, None, &[], &[]);
        assert_eq!(insights.outline_prompts.len(), 2);
        assert_eq!(insights.outline_prompts[0].seq, 1);
        assert_eq!(insights.outline_prompts[1].seq, 3);
        assert_eq!(
            insights.outline_prompts[1].preview,
            "Run phase 2 verification"
        );
    }

    fn make_simple_prompt(seq: u64, text: &str) -> TimelineItemView {
        let (display_text, slash_directive) = clean_user_prompt_presentation(text, &[]);
        TimelineItemView::UserPrompt {
            turn_id: None,
            seq,
            message_id: format!("u_{seq}"),
            text: text.into(),
            display_text,
            slash_directive,
            badges: Vec::new(),
            inferred_badges: Vec::new(),
            blocks: Vec::new(),
            timestamp_ms: Some(seq as i64 * 1_000),
        }
    }

    fn make_simple_reply(seq: u64, text: &str, streaming: bool) -> TimelineItemView {
        TimelineItemView::AssistantMessage {
            turn_id: None,
            seq,
            item_id: format!("a_{seq}"),
            text: text.into(),
            streaming,
            blocks: Vec::new(),
            timestamp_ms: Some(seq as i64 * 1_000),
        }
    }

    fn make_read_tool_step(seq: u64) -> TimelineItemView {
        make_tool(
            seq,
            ToolCallStatus::Completed,
            &format!("Read file_{seq}.rs"),
            ToolCallDetail::FileRead {
                path: format!("/repo/file_{seq}.rs"),
                start_line: None,
                end_line: None,
            },
            Vec::new(),
            seq as i64 * 1_000,
        )
    }

    fn make_shell_tool_step(seq: u64, status: ToolCallStatus) -> TimelineItemView {
        make_tool(
            seq,
            status,
            &format!("cmd_{seq}"),
            ToolCallDetail::Shell {
                command: format!("cmd_{seq}"),
                cwd: None,
                exit_code: Some(if status == ToolCallStatus::Completed {
                    0
                } else {
                    1
                }),
                output_preview: None,
            },
            Vec::new(),
            seq as i64 * 1_000,
        )
    }

    fn make_agent_msg(
        seq: u64,
        kind: AgentMessageKind,
        text: &str,
        event: Option<&str>,
        with_perm: bool,
    ) -> TimelineItemView {
        let (visibility, clean_text) = classify_agent_message(kind, text, event, with_perm);
        TimelineItemView::AgentMessage {
            turn_id: None,
            seq,
            message_id: format!("am_{seq}"),
            kind,
            source_agent_id: Some("ag_src".into()),
            source_host_id: Some("host_a".into()),
            source_title: Some("Worker".into()),
            event: event.map(str::to_string),
            display_source_agent_id: None,
            display_source_host_id: None,
            display_source_title: None,
            display_event: None,
            text: text.into(),
            permission_context: with_perm.then(|| orbit_protocol::PermissionCheckpointRef {
                agent_id: "ag_src".into(),
                host_id: Some("host_a".into()),
                request_id: "req_1".into(),
                title: "Approve".into(),
                detail: ToolCallDetail::FileRead {
                    path: "a.rs".into(),
                    start_line: None,
                    end_line: None,
                },
                allowed_decisions: vec!["allow_once".into()],
            }),
            delivery_status: None,
            delivery_turn_id: None,
            blocking_turn_id: None,
            queued_at_ms: None,
            dispatched_at_ms: None,
            settled_at_ms: None,
            visibility,
            clean_text,
            blocks: Vec::new(),
            timestamp_ms: Some(seq as i64 * 1_000),
        }
    }

    #[test]
    fn fold_hint_respects_threshold_12_and_recent_visible_8_boundaries() {
        for (step_count, expected_hidden) in [(11usize, 0u32), (12, 0), (13, 5), (25, 17)] {
            let mut items = vec![make_simple_prompt(1, "Work")];
            for i in 0..step_count {
                items.push(make_read_tool_step((i + 2) as u64));
            }
            items.push(make_simple_reply((step_count + 2) as u64, "Done.", false));

            let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
            assert_eq!(turns.len(), 1);
            let hint = turns[0]
                .fold_hint
                .as_ref()
                .expect("fold_hint should be populated");
            assert_eq!(hint.threshold, 12);
            assert_eq!(hint.recent_visible, 8);
            assert_eq!(
                hint.hidden_count, expected_hidden,
                "step_count={step_count}"
            );
            assert!(hint.is_worked_only_foldable);
            assert_eq!(hint.trailing_failure_start, None);
        }
    }

    #[test]
    fn fold_hint_worked_only_foldable_truth_table() {
        // 1. Pure tool steps + final settled reply -> true
        let pure_tools = vec![
            make_simple_prompt(1, "Do work"),
            make_read_tool_step(2),
            make_shell_tool_step(3, ToolCallStatus::Completed),
            make_simple_reply(4, "All done.", false),
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&pure_tools, Some("/repo"));
        assert!(
            turns[0]
                .fold_hint
                .as_ref()
                .expect("hint")
                .is_worked_only_foldable
        );

        // 2. Pure thinking-only (no action steps) -> false
        let thinking_only = vec![
            make_simple_prompt(1, "Think"),
            TimelineItemView::AssistantThinking {
                turn_id: None,
                seq: 2,
                item_id: "th1".into(),
                text: "Reasoning...".into(),
                timestamp_ms: Some(2_000),
            },
            make_simple_reply(3, "Answer.", false),
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&thinking_only, Some("/repo"));
        assert!(
            !turns[0]
                .fold_hint
                .as_ref()
                .expect("hint")
                .is_worked_only_foldable
        );

        // 3. With earlier assistant prose -> false
        let with_prose = vec![
            make_simple_prompt(1, "Multi-message"),
            make_read_tool_step(2),
            make_simple_reply(3, "Interim analysis.", false),
            make_read_tool_step(4),
            make_simple_reply(5, "Final conclusion.", false),
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&with_prose, Some("/repo"));
        assert!(
            !turns[0]
                .fold_hint
                .as_ref()
                .expect("hint")
                .is_worked_only_foldable
        );

        // 4. With notice -> false
        let with_notice = vec![
            make_simple_prompt(1, "With notice"),
            make_read_tool_step(2),
            TimelineItemView::Notice {
                seq: 3,
                turn_id: None,
                level: "warning".into(),
                message: "API retry".into(),
                retry: None,
                timestamp_ms: Some(3_000),
            },
            make_simple_reply(4, "Final.", false),
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&with_notice, Some("/repo"));
        assert!(
            !turns[0]
                .fold_hint
                .as_ref()
                .expect("hint")
                .is_worked_only_foldable
        );

        // 5. With compaction -> false
        let with_compaction = vec![
            make_simple_prompt(1, "With compaction"),
            make_read_tool_step(2),
            TimelineItemView::Notice {
                seq: 3,
                turn_id: None,
                level: "compaction".into(),
                message: "Context compacted".into(),
                retry: None,
                timestamp_ms: Some(3_000),
            },
            make_simple_reply(4, "Final.", false),
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&with_compaction, Some("/repo"));
        assert!(
            !turns[0]
                .fold_hint
                .as_ref()
                .expect("hint")
                .is_worked_only_foldable
        );

        // 6. With visible agent_message (failed finish notification) -> false
        let with_visible_am = vec![
            make_simple_prompt(1, "With failed worker"),
            make_read_tool_step(2),
            make_agent_msg(
                3,
                AgentMessageKind::FinishNotification,
                "Worker crashed",
                Some("failed"),
                false,
            ),
            make_simple_reply(4, "Final.", false),
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&with_visible_am, Some("/repo"));
        assert!(
            !turns[0]
                .fold_hint
                .as_ref()
                .expect("hint")
                .is_worked_only_foldable
        );

        // 6b. With hidden agent_message (routine finished notification) -> rejoins -> true
        let with_hidden_am = vec![
            make_simple_prompt(1, "With routine worker"),
            make_read_tool_step(2),
            make_agent_msg(
                3,
                AgentMessageKind::FinishNotification,
                "Worker done",
                Some("finished"),
                false,
            ),
            make_read_tool_step(4),
            make_simple_reply(5, "Final.", false),
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&with_hidden_am, Some("/repo"));
        assert!(
            turns[0]
                .fold_hint
                .as_ref()
                .expect("hint")
                .is_worked_only_foldable
        );

        // 7. Timers stay folded inside step groups -> `is_worked_only_foldable == true`,
        //    while promoted `handoff_worktree` milestones keep -> false.
        let with_timer = vec![
            make_simple_prompt(1, "Arm timer"),
            make_read_tool_step(2),
            make_tool(
                3,
                ToolCallStatus::Completed,
                "Schedule timer",
                ToolCallDetail::Generic {
                    tool_name: "mcp_orbit_orbit_timer".into(),
                    arguments_json: r#"{"action":"create","duration_seconds":60}"#.into(),
                },
                Vec::new(),
                3_000,
            ),
            make_simple_reply(4, "Armed.", false),
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&with_timer, Some("/repo"));
        assert!(
            turns[0]
                .fold_hint
                .as_ref()
                .expect("hint")
                .is_worked_only_foldable
        );

        let with_handoff = vec![
            make_simple_prompt(1, "Handoff"),
            make_tool(
                2,
                ToolCallStatus::Completed,
                "Handoff worktree",
                ToolCallDetail::Generic {
                    tool_name: "mcp_orbit_handoff_worktree".into(),
                    arguments_json: r#"{"direction":"worktree_to_local"}"#.into(),
                },
                Vec::new(),
                2_000,
            ),
            make_simple_reply(3, "Done.", false),
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&with_handoff, Some("/repo"));
        assert!(
            !turns[0]
                .fold_hint
                .as_ref()
                .expect("hint")
                .is_worked_only_foldable
        );
    }

    #[test]
    fn fold_hint_trailing_failure_start_matches_desktop_semantics() {
        // 1. All failed/denied -> Some(0)
        let all_failed = vec![
            make_shell_tool_step(1, ToolCallStatus::Failed),
            make_shell_tool_step(2, ToolCallStatus::Denied),
        ];
        assert_eq!(
            find_trailing_unrecovered_failure_start(&all_failed),
            Some(0)
        );

        // 2. All recovered by later completed tool -> None
        let all_recovered = vec![
            make_read_tool_step(1),
            make_shell_tool_step(2, ToolCallStatus::Failed),
            make_read_tool_step(3),
        ];
        assert_eq!(
            find_trailing_unrecovered_failure_start(&all_recovered),
            None
        );

        // 3. Mid-recovery followed by trailing failure + trailing thinking -> Some(2)
        let mid_recovered = vec![
            make_shell_tool_step(1, ToolCallStatus::Failed),
            make_read_tool_step(2),
            make_shell_tool_step(3, ToolCallStatus::Failed),
            TimelineItemView::AssistantThinking {
                seq: 4,
                turn_id: None,
                item_id: "th4".into(),
                text: "analyzing failure".into(),
                timestamp_ms: Some(4_000),
            },
        ];
        assert_eq!(
            find_trailing_unrecovered_failure_start(&mid_recovered),
            Some(2)
        );

        // 4. No tool calls at all -> None
        let no_tools = vec![TimelineItemView::AssistantThinking {
            seq: 1,
            turn_id: None,
            item_id: "th1".into(),
            text: "just thinking".into(),
            timestamp_ms: Some(1_000),
        }];
        assert_eq!(find_trailing_unrecovered_failure_start(&no_tools), None);

        // 5. Verified through StageTurnView::fold_hint end-to-end
        let mut turn_items = vec![make_simple_prompt(1, "Run checks")];
        turn_items.extend(mid_recovered);
        let (turns, _, _, _) = process_timeline_for_stage(&turn_items, Some("/repo"));
        assert_eq!(
            turns[0]
                .fold_hint
                .as_ref()
                .expect("hint")
                .trailing_failure_start,
            Some(2)
        );
    }

    #[test]
    fn agent_message_visibility_three_states_match_desktop_rules() {
        type VisibilityCase<'a> = (
            AgentMessageKind,
            &'a str,
            Option<&'a str>,
            bool,
            AgentMessageVisibility,
            Option<&'a str>,
        );
        let cases: &[VisibilityCase<'_>] = &[
            // Direct messages -> DirectPromptBubble
            (
                AgentMessageKind::DirectMessage,
                "Please inspect stage.rs",
                None,
                false,
                AgentMessageVisibility::DirectPromptBubble,
                Some("Please inspect stage.rs"),
            ),
            (
                AgentMessageKind::DirectMessage,
                "<orbit-system version=\"1\" kind=\"agent-message\" source-agent-id=\"ag_be\">\nSchema &amp; tests updated\n</orbit-system>",
                None,
                false,
                AgentMessageVisibility::DirectPromptBubble,
                Some("Schema & tests updated"),
            ),
            (
                AgentMessageKind::DirectMessage,
                "<orbit-fleet-delta rev=\"4\">\n- @w1 running\n</orbit-fleet-delta>\n\nCheck `<orbit-fleet-delta>` handling.",
                None,
                false,
                AgentMessageVisibility::DirectPromptBubble,
                Some("Check `<orbit-fleet-delta>` handling."),
            ),
            // Direct messages that are pure protocol/system noise -> Hidden
            (
                AgentMessageKind::DirectMessage,
                "",
                None,
                false,
                AgentMessageVisibility::Hidden,
                None,
            ),
            (
                AgentMessageKind::DirectMessage,
                "<orbit-fleet-state rev=\"1\">\n- a\n</orbit-fleet-state>",
                None,
                false,
                AgentMessageVisibility::Hidden,
                None,
            ),
            (
                AgentMessageKind::DirectMessage,
                "<orbit-fleet-delta rev=\"2\">\n- a\n</orbit-fleet-delta>",
                None,
                false,
                AgentMessageVisibility::Hidden,
                None,
            ),
            (
                AgentMessageKind::DirectMessage,
                "<orbit-system version=\"1\" kind=\"agent-notification\" event=\"finished\">\nDone\n</orbit-system>",
                None,
                false,
                AgentMessageVisibility::Hidden,
                None,
            ),
            (
                AgentMessageKind::DirectMessage,
                "<orbit-system version=\"1\" kind=\"heartbeat\">\nCheck timers\n</orbit-system>",
                None,
                false,
                AgentMessageVisibility::Hidden,
                None,
            ),
            // Conditional timer heartbeats (internal wakeups) -> Hidden unless carrying permission context
            (
                AgentMessageKind::Heartbeat,
                "[Conditional Timer timer_1 resolved: all_subagents]\n\nAll subagents settled.",
                Some("conditional_timer"),
                false,
                AgentMessageVisibility::Hidden,
                Some(
                    "[Conditional Timer timer_1 resolved: all_subagents]\n\nAll subagents settled.",
                ),
            ),
            (
                AgentMessageKind::Heartbeat,
                "[Conditional Timer timer_2 fired]",
                None,
                false,
                AgentMessageVisibility::Hidden,
                Some("[Conditional Timer timer_2 fired]"),
            ),
            (
                AgentMessageKind::Heartbeat,
                "[Conditional Timer timer_3 needs approval]",
                Some("conditional_timer"),
                true,
                AgentMessageVisibility::InlineCard,
                Some("[Conditional Timer timer_3 needs approval]"),
            ),
            // Heartbeat & permission_context -> InlineCard
            (
                AgentMessageKind::Heartbeat,
                "Checking background build",
                Some("heartbeat"),
                false,
                AgentMessageVisibility::InlineCard,
                Some("Checking background build"),
            ),
            (
                AgentMessageKind::DirectMessage,
                "Approve command",
                None,
                true,
                AgentMessageVisibility::InlineCard,
                Some("Approve command"),
            ),
            (
                AgentMessageKind::FinishNotification,
                "Needs permission",
                Some("finished"),
                true,
                AgentMessageVisibility::InlineCard,
                Some("Needs permission"),
            ),
            // Routine / canceled finish_notification -> Hidden
            (
                AgentMessageKind::FinishNotification,
                "Agent ag_w1 finished.\n\n<agent-response>All green</agent-response>",
                Some("finished"),
                false,
                AgentMessageVisibility::Hidden,
                Some("All green"),
            ),
            (
                AgentMessageKind::FinishNotification,
                "Stopped by user",
                Some("canceled"),
                false,
                AgentMessageVisibility::Hidden,
                Some("Stopped by user"),
            ),
            // Failed finish_notification (by event, header, or Error: line) -> InlineCard
            (
                AgentMessageKind::FinishNotification,
                "Worker crashed",
                Some("failed"),
                false,
                AgentMessageVisibility::InlineCard,
                Some("Worker crashed"),
            ),
            (
                AgentMessageKind::FinishNotification,
                "Agent ag_reporter (Reviewer) failed.\n\n<agent-response>Details</agent-response>",
                None,
                false,
                AgentMessageVisibility::InlineCard,
                Some("Details"),
            ),
            (
                AgentMessageKind::FinishNotification,
                "Agent ag_reporter (Reviewer) finished.\n\nError: disconnected\n<agent-response>Details</agent-response>",
                Some("finished"),
                false,
                AgentMessageVisibility::InlineCard,
                Some("Error: disconnected\n\nDetails"),
            ),
        ];
        assert!(cases.len() >= 12);

        for (idx, (kind, text, event, with_perm, expected_vis, expected_clean)) in
            cases.iter().enumerate()
        {
            let (vis, clean) = classify_agent_message(*kind, text, *event, *with_perm);
            assert_eq!(vis, *expected_vis, "case #{idx} visibility mismatch");
            assert_eq!(
                clean.as_deref(),
                *expected_clean,
                "case #{idx} clean_text mismatch"
            );
        }

        // UserPrompt display_text & slash_directive extraction
        let (disp, dir) = clean_user_prompt_presentation(
            "<WORKFLOW_INSTRUCTION command=\"/plan\">steps</WORKFLOW_INSTRUCTION>\n<USER_REQUEST>Build PR-3</USER_REQUEST>",
            &[],
        );
        assert_eq!(disp, "Build PR-3");
        assert_eq!(dir.as_deref(), Some("/plan"));

        let (disp_raw, dir_raw) = clean_user_prompt_presentation("/review check diff", &[]);
        assert_eq!(disp_raw, "check diff");
        assert_eq!(dir_raw.as_deref(), Some("/review"));

        let (disp_esc, dir_esc) = clean_user_prompt_presentation("\\/goal literal text", &[]);
        assert_eq!(disp_esc, "/goal literal text");
        assert_eq!(dir_esc, None);

        let (disp_path, dir_path) = clean_user_prompt_presentation("/usr/local/bin/orbit", &[]);
        assert_eq!(disp_path, "/usr/local/bin/orbit");
        assert_eq!(dir_path, None);

        // P1-18: ordinary markdown blockquote + fenced code block must never be swallowed
        let user_md = "> Guidelines:\n```ts\nconst x = 1;\n```";
        let (disp_md, dir_md) = clean_user_prompt_presentation(user_md, &[]);
        assert_eq!(disp_md, user_md);
        assert_eq!(dir_md, None);
    }

    #[test]
    fn turn_fold_hint_deserializes_partial_json_with_canonical_defaults() {
        let empty: TurnFoldHintView = serde_json::from_str("{}").expect("empty object");
        assert_eq!(empty.threshold, LONG_STEP_LIST_THRESHOLD);
        assert_eq!(empty.recent_visible, RECENT_VISIBLE_STEP_COUNT);
        assert_eq!(empty.hidden_count, 0);
        assert!(!empty.is_worked_only_foldable);
        assert_eq!(empty.trailing_failure_start, None);

        let partial: TurnFoldHintView =
            serde_json::from_str(r#"{"hidden_count": 3}"#).expect("partial object");
        assert_eq!(partial.threshold, 12);
        assert_eq!(partial.recent_visible, 8);
        assert_eq!(partial.hidden_count, 3);
        assert!(!partial.is_worked_only_foldable);
    }

    #[test]
    fn display_segments_merges_hidden_separators_and_assigns_per_group_fold_hints() {
        // Case 1: two StepGroups (7 + 6 = 13) separated only by a hidden routine finish notification
        let mut items_merged = vec![make_simple_prompt(1, "Run all checks")];
        let mut seq = 2u64;
        for _ in 0..7 {
            items_merged.push(make_read_tool_step(seq));
            seq += 1;
        }
        items_merged.push(TimelineItemView::AgentMessage {
            turn_id: None,
            seq,
            message_id: "hidden-fin".into(),
            kind: AgentMessageKind::FinishNotification,
            source_agent_id: Some("ag_w1".into()),
            source_host_id: Some("h1".into()),
            source_title: Some("Worker".into()),
            event: Some("finished".into()),
            display_source_agent_id: None,
            display_source_host_id: None,
            display_source_title: None,
            display_event: None,
            text: "Agent ag_w1 finished.\n\n<agent-response>ok</agent-response>".into(),
            permission_context: None,
            delivery_status: None,
            delivery_turn_id: None,
            blocking_turn_id: None,
            queued_at_ms: None,
            dispatched_at_ms: None,
            settled_at_ms: None,
            visibility: AgentMessageVisibility::Hidden,
            clean_text: Some("ok".into()),
            blocks: Vec::new(),
            timestamp_ms: Some(seq as i64 * 1_000),
        });
        seq += 1;
        for _ in 0..6 {
            items_merged.push(make_read_tool_step(seq));
            seq += 1;
        }
        items_merged.push(make_simple_reply(seq, "All green.", false));

        let (turns, _, _, _) = process_timeline_for_stage(&items_merged, Some("/repo"));
        assert_eq!(turns.len(), 1);
        let merged_turn = &turns[0];
        let disp = merged_turn
            .display_segments
            .as_ref()
            .expect("display_segments populated when hidden AgentMessage splits groups");
        assert_eq!(disp.len(), 2);
        match &disp[0] {
            TurnLiveSegmentView::StepGroup {
                items,
                work_ordinal,
                fold_hint,
                ..
            } => {
                assert_eq!(items.len(), 13);
                assert_eq!(*work_ordinal, 0);
                let fh = fold_hint.as_ref().expect("segment fold hint");
                assert_eq!(fh.hidden_count, 5);
                assert!(!fh.is_worked_only_foldable);
            }
            other => panic!("expected merged StepGroup, got {other:?}"),
        }
        assert!(
            merged_turn
                .fold_hint
                .as_ref()
                .expect("turn fold hint")
                .is_worked_only_foldable
        );

        // Case 2: two 13-step StepGroups separated by a visible InlineCard -> independent work_ordinal 0 and 1
        let mut items_split = vec![make_simple_prompt(1, "Two stages")];
        let mut s2 = 2u64;
        for _ in 0..13 {
            items_split.push(make_read_tool_step(s2));
            s2 += 1;
        }
        items_split.push(TimelineItemView::AgentMessage {
            turn_id: None,
            seq: s2,
            message_id: "visible-err".into(),
            kind: AgentMessageKind::FinishNotification,
            source_agent_id: Some("ag_w2".into()),
            source_host_id: Some("h1".into()),
            source_title: Some("Worker 2".into()),
            event: Some("failed".into()),
            display_source_agent_id: None,
            display_source_host_id: None,
            display_source_title: None,
            display_event: None,
            text: "Worker failed".into(),
            permission_context: None,
            delivery_status: None,
            delivery_turn_id: None,
            blocking_turn_id: None,
            queued_at_ms: None,
            dispatched_at_ms: None,
            settled_at_ms: None,
            visibility: AgentMessageVisibility::InlineCard,
            clean_text: Some("Worker failed".into()),
            blocks: Vec::new(),
            timestamp_ms: Some(s2 as i64 * 1_000),
        });
        s2 += 1;
        for _ in 0..12 {
            items_split.push(make_read_tool_step(s2));
            s2 += 1;
        }
        items_split.push(make_shell_tool_step(s2, ToolCallStatus::Failed));
        s2 += 1;
        items_split.push(make_simple_reply(s2, "Done with error.", false));

        let (split_turns, _, _, _) = process_timeline_for_stage(&items_split, Some("/repo"));
        let st = &split_turns[0];
        assert!(st.display_segments.is_none());
        assert!(
            !st.fold_hint
                .as_ref()
                .expect("turn fold hint")
                .is_worked_only_foldable
        );
        let step_groups: Vec<_> = st
            .live_segments
            .iter()
            .filter_map(|seg| match seg {
                TurnLiveSegmentView::StepGroup {
                    work_ordinal,
                    fold_hint,
                    items,
                    ..
                } => Some((*work_ordinal, fold_hint.as_ref(), items.len())),
                _ => None,
            })
            .collect();
        assert_eq!(step_groups.len(), 2);
        assert_eq!(step_groups[0].0, 0);
        assert_eq!(step_groups[0].2, 13);
        assert_eq!(step_groups[0].1.expect("fh0").hidden_count, 5);
        assert_eq!(step_groups[0].1.expect("fh0").trailing_failure_start, None);
        assert_eq!(step_groups[1].0, 1);
        assert_eq!(step_groups[1].2, 13);
        assert_eq!(step_groups[1].1.expect("fh1").hidden_count, 5);
        assert_eq!(
            step_groups[1].1.expect("fh1").trailing_failure_start,
            Some(12)
        );
    }

    #[test]
    fn personal_agent_finish_reports_split_after_busy_dispatch_idle_queue_and_coalesce_batches() {
        use chrono::Utc;
        use orbit_protocol::{AgentMessageDeliveryStatus, TimelineEvent, TimelinePayload};

        // 1. REAL daemon mid-turn order: User asks PA -> PA runs a tool call -> Worker finishes
        //    WHILE Turn 1 is still running (`seq 3`, `blocking_turn_id = Some("turn_1")`) ->
        //    Turn 1 finishes with its assistant reply (`seq 4`) -> `Dispatched` (`seq 5`) ->
        //    PA summarizes worker (`seq 6`). Turn 0 MUST keep `seq 4` (never stolen!) and Turn 1
        //    MUST open cleanly for `fin_busy` + `seq 6`!
        let now = Utc::now();
        let events = vec![
            TimelineEvent {
                seq: 1,
                epoch: 1,
                agent_id: "ag_pa".into(),
                turn_id: Some("turn_1".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u_1".into(),
                    text: "Check git status".into(),
                    badges: Vec::new(),
                },
            },
            TimelineEvent {
                seq: 2,
                epoch: 1,
                agent_id: "ag_pa".into(),
                turn_id: Some("turn_1".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantThinking {
                    item_id: "th_1".into(),
                    text: "Checking git status...".into(),
                },
            },
            TimelineEvent {
                seq: 3,
                epoch: 1,
                agent_id: "ag_pa".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::AgentMessage {
                    message_id: "fin_busy".into(),
                    kind: AgentMessageKind::FinishNotification,
                    source_agent_id: Some("ag_w1".into()),
                    source_host_id: Some("host_mac".into()),
                    source_title: Some("Fix Login".into()),
                    event: Some("finished".into()),
                    text: "Fixed login bug.".into(),
                    permission_context: None,
                    delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                    delivery_turn_id: None,
                    blocking_turn_id: Some("turn_1".into()),
                    queued_at_ms: Some(1_000),
                    dispatched_at_ms: None,
                    settled_at_ms: None,
                },
            },
            TimelineEvent {
                seq: 4,
                epoch: 1,
                agent_id: "ag_pa".into(),
                turn_id: Some("turn_1".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "a_1".into(),
                    text: "Your git status is clean.".into(),
                    streaming: false,
                },
            },
            TimelineEvent {
                seq: 5,
                epoch: 1,
                agent_id: "ag_pa".into(),
                turn_id: Some("turn_2".into()),
                timestamp: now,
                payload: TimelinePayload::AgentMessageDeliveryUpdated {
                    message_id: "fin_busy".into(),
                    status: AgentMessageDeliveryStatus::Dispatched,
                    delivery_turn_id: Some("turn_2".into()),
                    blocking_turn_id: None,
                    timestamp_ms: 1_500,
                },
            },
            TimelineEvent {
                seq: 6,
                epoch: 1,
                agent_id: "ag_pa".into(),
                turn_id: Some("turn_2".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "a_2".into(),
                    text: "Fix Login finished successfully.".into(),
                    streaming: false,
                },
            },
            // 2. Idle PA receives coalesced 2-worker batch (`Queued` with `blocking_turn_id: None`)
            //    -> W2 must split IMMEDIATELY (no idle flicker), and W3 must stay in the SAME report turn!
            TimelineEvent {
                seq: 7,
                epoch: 1,
                agent_id: "ag_pa".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::AgentMessage {
                    message_id: "fin_batch_a".into(),
                    kind: AgentMessageKind::FinishNotification,
                    source_agent_id: Some("ag_w2".into()),
                    source_host_id: Some("host_mac".into()),
                    source_title: Some("Build iOS".into()),
                    event: Some("finished".into()),
                    text: "iOS build succeeded.".into(),
                    permission_context: None,
                    delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                    delivery_turn_id: None,
                    blocking_turn_id: None,
                    queued_at_ms: Some(2_000),
                    dispatched_at_ms: None,
                    settled_at_ms: None,
                },
            },
            TimelineEvent {
                seq: 8,
                epoch: 1,
                agent_id: "ag_pa".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::AgentMessage {
                    message_id: "fin_batch_b".into(),
                    kind: AgentMessageKind::FinishNotification,
                    source_agent_id: Some("ag_w3".into()),
                    source_host_id: Some("host_linux".into()),
                    source_title: Some("Run E2E".into()),
                    event: Some("finished".into()),
                    text: "E2E green.".into(),
                    permission_context: None,
                    delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                    delivery_turn_id: None,
                    blocking_turn_id: None,
                    queued_at_ms: Some(2_050),
                    dispatched_at_ms: None,
                    settled_at_ms: None,
                },
            },
            TimelineEvent {
                seq: 9,
                epoch: 1,
                agent_id: "ag_pa".into(),
                turn_id: Some("turn_3".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "a_3".into(),
                    text: "Both iOS build and E2E passed.".into(),
                    streaming: false,
                },
            },
        ];

        let delivery_updates = crate::viewmodel::collect_delivery_updates(&events);
        assert!(
            delivery_updates["fin_busy"].blocking_turn_cleared,
            "Dispatched update must clear blocking_turn_id"
        );
        let empty_perms = std::collections::HashMap::new();
        let empty_qs = std::collections::HashMap::new();
        let mut md_cache = std::collections::HashMap::new();
        let mut stream_md_cache = std::collections::HashMap::new();
        let items: Vec<TimelineItemView> = events
            .iter()
            .filter_map(|ev| {
                crate::viewmodel::render_timeline_event_view(
                    "ag_pa",
                    Some("/repo"),
                    ev,
                    &empty_perms,
                    &empty_qs,
                    &delivery_updates,
                    false,
                    &mut md_cache,
                    &mut stream_md_cache,
                )
            })
            .collect();

        let pa = process_timeline_turns_slice_with_options(&items, 0, 0, Some("/repo"), true);
        assert_eq!(
            pa.turns.len(),
            3,
            "Expected Turn 0 (chat), Turn 1 (dispatched busy finish), Turn 2 (coalesced 2-worker finish)"
        );
        // Critical regression check: Turn 0 MUST retain its own assistant reply ("Your git status is clean.")
        assert!(
            matches!(
                &pa.turns[0].terminal_reply,
                Some(TimelineItemView::AssistantMessage { text, .. }) if text.contains("git status is clean")
            ),
            "Mid-turn finish notification must NEVER steal Turn 0's assistant reply"
        );
        assert!(pa.turns[1].user_prompt.is_none());
        assert!(matches!(
            &pa.turns[1].agent_message,
            Some(TimelineItemView::AgentMessage { message_id, blocking_turn_id, .. })
                if message_id == "fin_busy" && blocking_turn_id.is_none()
        ));
        assert!(
            matches!(
                &pa.turns[1].terminal_reply,
                Some(TimelineItemView::AssistantMessage { text, .. }) if text.contains("Fix Login finished")
            ),
            "Turn 1 must contain only the finish report's assistant summary"
        );
        assert!(pa.turns[2].user_prompt.is_none());
        assert!(matches!(
            &pa.turns[2].agent_message,
            Some(TimelineItemView::AgentMessage { message_id, .. }) if message_id == "fin_batch_a"
        ));
        assert!(
            pa.turns[2].live_segments.iter().any(|seg| matches!(
                seg,
                TurnLiveSegmentView::AgentMessage {
                    item: TimelineItemView::AgentMessage { message_id, .. },
                    ..
                } if message_id == "fin_batch_b"
            )),
            "Second coalesced finish must remain inside Turn 2 rather than spawning an empty turn"
        );

        // 3. Incremental live streaming delta on Turn 1 (idx 4) must walk back shared interleaved
        //    starts (`turn_item_starts[1] == turn_item_starts[0]`) and NEVER duplicate Turn 0's reply!
        assert_eq!(pa.turn_item_starts[0], pa.turn_item_starts[1]);
        let base_item_idx = 4usize; // Turn 1's AssistantMessage item
        let mut replace_from_turn_idx = pa
            .turn_item_starts
            .partition_point(|&start| start <= base_item_idx)
            .saturating_sub(1);
        while replace_from_turn_idx > 0
            && pa.turn_item_starts[replace_from_turn_idx]
                == pa.turn_item_starts[replace_from_turn_idx - 1]
        {
            replace_from_turn_idx -= 1;
        }
        assert_eq!(replace_from_turn_idx, 0);
        let inc = process_timeline_turns_slice_with_options(
            &items[..5],
            pa.turn_item_starts[replace_from_turn_idx],
            replace_from_turn_idx as u32,
            Some("/repo"),
            true,
        );
        assert_eq!(inc.turns.len(), 2);
        assert!(
            !inc.turns[1].live_segments.iter().any(|seg| matches!(
                seg,
                TurnLiveSegmentView::AssistantMessage {
                    item: TimelineItemView::AssistantMessage { text, .. },
                    ..
                } if text.contains("git status is clean")
            )),
            "Incremental streaming rebuild on Turn 1 must NEVER duplicate Turn 0's assistant reply"
        );
    }

    #[test]
    fn p1_2_agent_message_clean_envelope_meta_and_timer_milestone_parity() {
        // 1. Whitespace around `=` in kind = "agent-notification" must still classify as Hidden
        let (vis, clean) = classify_agent_message(
            AgentMessageKind::DirectMessage,
            "<orbit-system version = \"1\" kind = \"agent-notification\" event = \"finished\">\nAll done\n</orbit-system>",
            None,
            false,
        );
        assert_eq!(vis, AgentMessageVisibility::Hidden);
        assert_eq!(clean, None);

        // 2. Literal `<permission-requested>` must NOT be truncated
        let literal = "Please keep <permission-requested> in this example.";
        let (vis_lit, clean_lit) =
            classify_agent_message(AgentMessageKind::DirectMessage, literal, None, false);
        assert_eq!(vis_lit, AgentMessageVisibility::DirectPromptBubble);
        assert_eq!(clean_lit.as_deref(), Some(literal));

        // 3. Envelope source metadata extraction for cross-host navigation
        let meta = parse_orbit_system_envelope_meta(
            "<orbit-system version=\"1\" kind=\"agent-message\" source-agent-id=\"ag_remote\" source-host-id=\"host_eu\" source-agent-title=\"Reviewer\" event=\"review\">\nLGTM\n</orbit-system>",
        )
        .expect("envelope meta");
        assert_eq!(meta.source_agent_id.as_deref(), Some("ag_remote"));
        assert_eq!(meta.source_host_id.as_deref(), Some("host_eu"));
        assert_eq!(meta.source_title.as_deref(), Some("Reviewer"));
        assert_eq!(meta.event.as_deref(), Some("review"));

        // 4. Timers stay folded inside step groups (no longer promoted as external milestones),
        //    while worktree handoff remains a promoted milestone.
        let timer_tool = make_tool(
            2,
            ToolCallStatus::Completed,
            "Orbit timer",
            ToolCallDetail::Generic {
                tool_name: "mcp_orbit_orbit_timer".into(),
                arguments_json: r#"{"action":null,"duration_seconds":5}"#.into(),
            },
            Vec::new(),
            2_000,
        );
        assert!(!is_promoted_state_change_milestone(&timer_tool));

        let handoff_tool = make_tool(
            3,
            ToolCallStatus::Completed,
            "Handoff worktree",
            ToolCallDetail::Generic {
                tool_name: "mcp_orbit_handoff_worktree".into(),
                arguments_json: r#"{"direction":"worktree_to_local"}"#.into(),
            },
            Vec::new(),
            3_000,
        );
        assert!(is_promoted_state_change_milestone(&handoff_tool));
    }

    #[test]
    fn derive_session_insights_classifies_schedule_timer_background_task_as_timer_kind() {
        let make_timer_card = |is_bg_waiting: bool, status_label: &str| AgentCardView {
            agent_id: "ag_timer".into(),
            workspace_id: "ws_1".into(),
            cwd: "/repo".into(),
            title: "Timer session".into(),
            provider: orbit_protocol::ProviderKind::Antigravity,
            provider_label: "Antigravity".into(),
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::Default,
            status: if is_bg_waiting {
                orbit_protocol::AgentStatus::AutonomousWakeup {
                    turn_id: "bgwait_timer".into(),
                    source: "waiting:1 timer".into(),
                }
            } else {
                orbit_protocol::AgentStatus::Idle
            },
            status_label: status_label.into(),
            is_running: false,
            is_foreground_running: false,
            is_background_waiting: is_bg_waiting,
            supports_fast_mode: false,
            is_awaiting_permission: false,
            has_background_tasks: false,
            has_armed_timers: is_bg_waiting,
            has_running_subagents: false,
            has_pending_async_work: is_bg_waiting,
            waiting_on: None,
            foreground_started_at_ms: None,
            attention: orbit_protocol::AttentionState::None,
            latest_seq: 11,
            seen_seq: 11,
            read_seq: 11,
            is_unread: false,
            is_pinned: false,
            archived_at_rfc3339: None,
            created_at_rfc3339: None,
            last_human_prompt_at_rfc3339: None,
            updated_at_rfc3339: "2026-12-01T00:00:00Z".into(),
            parent_agent_id: None,
            parent_host_id: None,
            profile_id: None,
            background: false,
            auto_archive: false,
            labels: HashMap::new(),
            queued_prompts: Vec::new(),
            rejected_queue_ids: Vec::new(),
            handle: None,
            cluster_suggestion: None,
            worktree_branch: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
        };

        let cur = make_timer_card(true, "Waiting for 1 timer");
        let running_timer = vec![TimelineItemView::ToolCall {
            seq: 10,
            turn_id: None,
            call_id: "call_sched_1".into(),
            status: ToolCallStatus::Running,
            summary_title: "Run schedule".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "Run schedule".into(),
                arguments_json:
                    r#"{"DurationSeconds":300,"Prompt":"Check CI pipeline","TimerCondition":"any"}"#
                        .into(),
            },
            background_task: Some(orbit_protocol::BackgroundTaskInfo {
                task_id: Some("sess/task-5357".into()),
                label: Some("Timer: 5m, Prompt: Check CI pipeline".into()),
                log_path: None,
            }),
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(1_000),
        }];

        let insights = derive_session_insights(&running_timer, Some("/repo"), Some(&cur), &[], &[]);
        assert_eq!(insights.background_tasks.len(), 1);
        let task = &insights.background_tasks[0];
        assert_eq!(task.kind, SessionBackgroundTaskKind::Timer);
        assert_eq!(task.title, "Timer · 5m · Check CI pipeline");
        assert_eq!(task.output_preview.as_deref(), Some("Check CI pipeline"));
        assert_eq!(task.subtitle, "5m · any");

        // When the timer completes, it clears cleanly from active background_tasks.
        let mut completed_timer = running_timer;
        completed_timer.push(TimelineItemView::ToolCall {
            seq: 11,
            turn_id: None,
            call_id: "call_sched_1".into(),
            status: ToolCallStatus::Completed,
            summary_title: "Run schedule".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "schedule".into(),
                arguments_json: "{}".into(),
            },
            background_task: Some(orbit_protocol::BackgroundTaskInfo {
                task_id: Some("sess/task-5357".into()),
                label: Some("Timer: 5m".into()),
                log_path: None,
            }),
            step_descriptor: None,
            diff_files: Vec::new(),
            timestamp_ms: Some(301_000),
        });
        let idle = make_timer_card(false, "Idle");
        let settled_insights =
            derive_session_insights(&completed_timer, Some("/repo"), Some(&idle), &[], &[]);
        assert!(settled_insights.background_tasks.is_empty());
    }

    #[test]
    fn closed_or_archived_agent_suppresses_stale_unresolved_permission_and_question_cards() {
        let mut items = vec![
            TimelineItemView::PermissionRequest {
                turn_id: None,
                seq: 1,
                request_id: "perm_stale".into(),
                title: "ls -la".into(),
                detail: ToolCallDetail::Generic {
                    tool_name: "shell".into(),
                    arguments_json: "{}".into(),
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                resolved_decision: None,
                guardian_assessment: None,
                plan_approval: None,
                diff_files: Vec::new(),
                timestamp_ms: Some(1_000),
            },
            TimelineItemView::QuestionRequest {
                turn_id: None,
                seq: 2,
                request_id: "q_stale".into(),
                questions: vec![],
                resolved_answers: None,
                timestamp_ms: Some(1_100),
            },
        ];

        let closed_card = AgentCardView {
            agent_id: "ag_closed".into(),
            workspace_id: "ws_1".into(),
            cwd: "/repo".into(),
            title: "Closed".into(),
            provider: orbit_protocol::ProviderKind::Antigravity,
            provider_label: "Antigravity".into(),
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::Default,
            status: orbit_protocol::AgentStatus::Closed,
            status_label: "Closed".into(),
            is_running: false,
            is_foreground_running: false,
            is_background_waiting: false,
            supports_fast_mode: false,
            is_awaiting_permission: false,
            has_background_tasks: false,
            has_armed_timers: false,
            has_running_subagents: false,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            attention: orbit_protocol::AttentionState::None,
            latest_seq: 2,
            seen_seq: 2,
            read_seq: 2,
            is_unread: false,
            created_at_rfc3339: None,
            last_human_prompt_at_rfc3339: None,
            updated_at_rfc3339: "2026-11-30T00:00:00Z".into(),
            parent_agent_id: None,
            parent_host_id: None,
            archived_at_rfc3339: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            queued_prompts: vec![],
            rejected_queue_ids: vec![],
            handle: Some("closed".into()),
            cluster_suggestion: None,
            worktree_branch: None,
            task_summary: None,
            labels: std::collections::HashMap::new(),
            is_pinned: false,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
        };

        let (perms, qs, plan, _, _) =
            collect_stage_auxiliary_state(&items, Some("/repo"), Some(&closed_card), &[], &[]);
        assert!(
            perms.is_empty(),
            "Closed session must not show stale pending permissions"
        );
        assert!(
            qs.is_empty(),
            "Closed session must not show stale pending questions"
        );
        assert!(plan.is_none());

        settle_timeline_items_for_finished_session(&mut items, ToolCallStatus::Failed);
        assert!(matches!(
            &items[0],
            TimelineItemView::PermissionRequest {
                resolved_decision: Some(dec),
                ..
            } if dec == "cancelled"
        ));
        assert!(matches!(
            &items[1],
            TimelineItemView::QuestionRequest {
                resolved_answers: Some(ans),
                ..
            } if ans.is_empty()
        ));
    }

    #[test]
    fn tool_icon_kind_and_stage_turn_precomputed_verdicts_match_cross_platform_rules() {
        let mcp = describe_tool_detail(
            ToolCallStatus::Completed,
            "Query DB",
            &ToolCallDetail::Generic {
                tool_name: "mcp_ninedata_query".into(),
                arguments_json: "{\"sql\":\"select 1\"}".into(),
            },
            &[],
            None,
        );
        assert_eq!(mcp.icon_kind, ToolIconKind::Mcp);
        assert!(mcp.has_expandable_detail);

        let web = describe_tool_detail(
            ToolCallStatus::Completed,
            "search_web",
            &ToolCallDetail::Search {
                query: "rust napi".into(),
                scope: None,
            },
            &[],
            None,
        );
        assert_eq!(web.icon_kind, ToolIconKind::Web);

        let items = vec![
            TimelineItemView::UserPrompt {
                seq: 10,
                turn_id: Some("t1".into()),
                message_id: "u1".into(),
                text: "Hello".into(),
                display_text: "Hello".into(),
                slash_directive: None,
                badges: vec![],
                inferred_badges: vec![],
                blocks: vec![],
                timestamp_ms: Some(1_000),
            },
            TimelineItemView::AssistantMessage {
                seq: 12,
                turn_id: Some("t1".into()),
                item_id: "a1".into(),
                text: "  Final reply text  ".into(),
                streaming: false,
                blocks: vec![],
                timestamp_ms: Some(4_500),
            },
        ];
        let mut turns = process_timeline_turns_slice(&items, 0, 0, Some("/repo")).turns;
        assert_eq!(turns.len(), 1);
        let turn = turns.remove(0);
        assert!(turn.has_visible_body);
        assert_eq!(turn.fork_up_to_seq, Some(12));
        assert_eq!(turn.footer_reply_text.as_deref(), Some("Final reply text"));
        assert_eq!(turn.effective_work_duration_ms, Some(3_500));
        assert_eq!(resolve_active_turn_key(&[turn], None, &[], &[]), None);
    }

    #[test]
    fn strip_workspace_prefix_handles_windows_paths_and_worktrees() {
        assert_eq!(
            strip_workspace_prefix(
                r"C:\Users\alice\workspace\my-app\src\main.rs",
                Some(r"C:\Users\alice\workspace\my-app"),
            ),
            "src/main.rs"
        );
        assert_eq!(
            strip_workspace_prefix(
                r"\\?\C:\Users\alice\workspace\my-app\src\lib.rs",
                Some(r"C:\Users\alice\workspace\my-app\"),
            ),
            "src/lib.rs"
        );
        assert_eq!(
            strip_workspace_prefix(
                r"C:\Users\alice\.orbit\worktrees\my-app-feat\apps\desktop\src\App.tsx",
                Some(r"C:\Users\alice\.orbit\worktrees\my-app-feat"),
            ),
            "apps/desktop/src/App.tsx"
        );
        assert_eq!(
            strip_workspace_prefix(
                r"src\components\App.tsx",
                Some(r"C:\Users\alice\workspace\my-app"),
            ),
            "src/components/App.tsx"
        );
    }

    #[test]
    fn derive_session_insights_ignores_running_provider_subagents_when_parent_archived_closed_or_errored()
     {
        use chrono::Utc;
        use orbit_protocol::{AgentStatus, ProviderKind, SessionMode};

        let now = Utc::now();
        let ps_running = vec![ProviderSubagentDescriptor {
            subagent_id: "ps_stale_1".into(),
            parent_agent_id: "ag_parent".into(),
            parent_subagent_id: None,
            title: "Stale Researcher".into(),
            subtitle: Some("Investigating".into()),
            model: None,
            status: ProviderSubagentStatus::Running,
            created_at: now,
            updated_at: now,
        }];

        let make_parent = |status: AgentStatus, archived: bool| AgentCardView {
            agent_id: "ag_parent".into(),
            workspace_id: "ws_1".into(),
            cwd: r"C:\Users\alice\workspace\my-app".into(),
            title: "Parent".into(),
            provider: ProviderKind::Antigravity,
            provider_label: "Antigravity".into(),
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            status,
            status_label: "Idle".into(),
            is_running: false,
            is_foreground_running: false,
            is_background_waiting: false,
            supports_fast_mode: false,
            has_background_tasks: false,
            has_armed_timers: false,
            has_running_subagents: false,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            is_awaiting_permission: false,
            parent_agent_id: None,
            parent_host_id: None,
            profile_id: None,
            background: false,
            auto_archive: false,
            attention: orbit_protocol::AttentionState::None,
            archived_at_rfc3339: archived.then(|| "2026-12-03T00:00:00Z".to_string()),
            labels: HashMap::new(),
            latest_seq: 10,
            created_at_rfc3339: None,
            last_human_prompt_at_rfc3339: None,
            updated_at_rfc3339: "2026-12-03T00:00:00Z".into(),
            is_pinned: false,
            seen_seq: 0,
            read_seq: 0,
            is_unread: false,
            queued_prompts: Vec::new(),
            rejected_queue_ids: Vec::new(),
            handle: None,
            cluster_suggestion: None,
            worktree_branch: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
        };

        for parent in [
            make_parent(AgentStatus::Idle, true),
            make_parent(AgentStatus::Closed, false),
            make_parent(
                AgentStatus::Error {
                    message: "boom".into(),
                    recoverable: true,
                },
                false,
            ),
        ] {
            let insights = derive_session_insights_borrowed::<TimelineItemView>(
                &[],
                Some(&parent.cwd),
                Some(&parent),
                &[],
                &ps_running,
            );
            assert!(
                insights
                    .subagents
                    .iter()
                    .all(|s| s.status != ToolCallStatus::Running),
                "stale Running provider subagent must not spin when parent is archived/closed/errored"
            );
        }
    }

    #[test]
    fn coalesces_consecutive_api_retry_notices_in_place_and_marks_recovery() {
        let mk_retry = |seq: u64, attempt: u32, level: &str| {
            crate::viewmodel::build_projected_notice_item(
                seq,
                None,
                level.to_string(),
                format!(
                    "API error (attempt {attempt}): transport error (Unavailable, HTTP 503): No capacity available for model gemini-4-neon-xhigh on the server: UNAVAILABLE (code 503): No capacity available for model gemini-4-neon-xhigh on the server"
                ),
                Some((seq * 1000) as i64),
            )
        };

        // 1. Active unrecovered burst (legacy pre-upgrade history starting at attempt 4..8)
        let active_items = vec![
            make_simple_prompt(1, "Run repair"),
            make_read_tool_step(2),
            mk_retry(16, 4, "warning"),
            mk_retry(17, 5, "warning"),
            mk_retry(20, 6, "warning"),
            mk_retry(21, 7, "warning"),
            mk_retry(24, 8, "error"),
        ];
        let (turns_active, _, _, _) = process_timeline_for_stage(&active_items, Some("/repo"));
        let t_active = &turns_active[0];
        assert_eq!(t_active.notices.len(), 1);
        assert_eq!(t_active.fork_up_to_seq, Some(24));
        let notice_segs: Vec<_> = t_active
            .live_segments
            .iter()
            .filter_map(|s| match s {
                TurnLiveSegmentView::Notice { key, item } => Some((key.as_str(), item)),
                _ => None,
            })
            .collect();
        assert_eq!(notice_segs.len(), 1);
        assert_eq!(notice_segs[0].0, "notice-16");
        match notice_segs[0].1 {
            TimelineItemView::Notice {
                level,
                message,
                retry: Some(meta),
                ..
            } => {
                assert_eq!(level, "error");
                assert_eq!(meta.attempt, 8);
                assert_eq!(meta.merged_count, 5);
                assert!(!meta.recovered);
                assert_eq!(
                    message,
                    "API error (attempt 8): transport error (Unavailable, HTTP 503): No capacity available for model gemini-4-neon-xhigh on the server"
                );
            }
            other => panic!("expected coalesced retry notice, got {other:?}"),
        }

        // 2. Once forward progress follows, key stays `notice-16`, tone softens to warning, and `recovered = true`
        let mut recovered_items = active_items.clone();
        recovered_items.push(make_simple_reply(30, "Completed iteration.", false));
        let (turns_rec, _, _, _) = process_timeline_for_stage(&recovered_items, Some("/repo"));
        let t_rec = &turns_rec[0];
        assert_eq!(t_rec.notices.len(), 1);
        let rec_seg = t_rec
            .live_segments
            .iter()
            .find_map(|s| match s {
                TurnLiveSegmentView::Notice { key, item } => Some((key.as_str(), item)),
                _ => None,
            })
            .expect("recovered notice segment");
        assert_eq!(rec_seg.0, "notice-16");
        match rec_seg.1 {
            TimelineItemView::Notice {
                level,
                message,
                retry: Some(meta),
                ..
            } => {
                assert_eq!(level, "warning");
                assert!(meta.recovered);
                assert_eq!(meta.attempt, 8);
                assert!(message.starts_with("API error (recovered after 8 retries): "));
            }
            other => panic!("expected recovered retry notice, got {other:?}"),
        }

        // 3. Two distinct bursts separated by real tool work remain two distinct segments
        let two_bursts = vec![
            make_simple_prompt(1, "Two bursts"),
            mk_retry(2, 1, "warning"),
            mk_retry(3, 2, "warning"),
            make_read_tool_step(4),
            mk_retry(5, 1, "warning"),
        ];
        let (turns_two, _, _, _) = process_timeline_for_stage(&two_bursts, Some("/repo"));
        assert_eq!(turns_two[0].notices.len(), 2);
    }

    #[test]
    fn display_segments_suppress_hidden_wakeups_dedup_consecutive_and_rejoin_step_groups() {
        let items = vec![
            make_simple_prompt(1, "Run checks"),
            make_read_tool_step(2),
            TimelineItemView::Notice {
                seq: 3,
                turn_id: None,
                level: "wakeup".into(),
                message: "Waiting for background task".into(),
                retry: None,
                timestamp_ms: Some(1_100),
            },
            TimelineItemView::Notice {
                seq: 4,
                turn_id: None,
                level: "wakeup".into(),
                message: "Resumed from background task".into(),
                retry: None,
                timestamp_ms: Some(1_200),
            },
            make_read_tool_step(5),
            TimelineItemView::Notice {
                seq: 6,
                turn_id: None,
                level: "wakeup".into(),
                message: "Waking up from schedule".into(),
                retry: None,
                timestamp_ms: Some(1_800),
            },
            TimelineItemView::Notice {
                seq: 7,
                turn_id: None,
                level: "wakeup".into(),
                message: "Waking up from schedule".into(),
                retry: None,
                timestamp_ms: Some(1_900),
            },
            TimelineItemView::AssistantMessage {
                seq: 8,
                turn_id: None,
                item_id: "m1".into(),
                text: "All green.".into(),
                streaming: false,
                blocks: Vec::new(),
                timestamp_ms: Some(2_500),
            },
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&items, Some("/repo"));
        assert_eq!(turns.len(), 1);
        let disp = turns[0]
            .display_segments
            .as_ref()
            .expect("display_segments populated when hidden wakeups stripped");
        assert_eq!(
            disp.len(),
            3,
            "adjacent step groups rejoined across hidden wakeups and duplicate visible wakeups collapsed"
        );
        assert!(
            matches!(&disp[0], TurnLiveSegmentView::StepGroup { items, .. } if items.len() == 2)
        );
        assert!(matches!(
            &disp[1],
            TurnLiveSegmentView::Wakeup { label, .. } if label == "Waking up from schedule"
        ));
        assert!(matches!(
            &disp[2],
            TurnLiveSegmentView::AssistantMessage { .. }
        ));
        // A turn with ONLY hidden wakeups between step groups becomes worked-only foldable.
        let hidden_only_items = vec![
            make_simple_prompt(10, "Hidden only"),
            make_read_tool_step(11),
            TimelineItemView::Notice {
                seq: 12,
                turn_id: None,
                level: "wakeup".into(),
                message: "Resumed from background task".into(),
                retry: None,
                timestamp_ms: Some(1_200),
            },
            make_read_tool_step(13),
            TimelineItemView::AssistantMessage {
                seq: 14,
                turn_id: None,
                item_id: "m2".into(),
                text: "Done.".into(),
                streaming: false,
                blocks: Vec::new(),
                timestamp_ms: Some(2_500),
            },
        ];
        let (turns_hidden, _, _, _) = process_timeline_for_stage(&hidden_only_items, Some("/repo"));
        assert!(
            turns_hidden[0]
                .fold_hint
                .as_ref()
                .is_some_and(|h| h.is_worked_only_foldable),
            "fold_hint reflects hidden-wakeup removal"
        );
        assert!(is_hidden_wakeup_label("已从后台任务恢复 (build)"));
        assert!(is_hidden_wakeup_label("バックグラウンドタスクから再開"));
        assert!(is_waiting_wakeup_label("Waiting for: build"));
        assert!(is_waiting_wakeup_label("Waiting for..."));
        assert!(!is_waiting_wakeup_label("Waiting forever"));
        assert!(!is_hidden_wakeup_label("Waking up from schedule"));

        // Verify assign_subagent_entry_avatars is invariant under status reordering
        // even when entries share colliding seeds.
        let mk_entry = |id: &str| SessionSubagentEntryView {
            id: id.into(),
            role: "Worker".into(),
            prompt_preview: String::new(),
            status: ToolCallStatus::Running,
            child_agent_id: Some("hello".into()),
            provider_subagent_id: None,
            last_seq: 1,
            host_id: None,
            host_name: None,
            parent_agent_id: None,
            parent_host_id: None,
            depth: 1,
            lineage: Vec::new(),
            avatar_slug: None,
        };
        let mut order_ab = vec![mk_entry("call_a"), mk_entry("call_b")];
        assign_subagent_entry_avatars(&mut order_ab);
        let mut order_ba = vec![mk_entry("call_b"), mk_entry("call_a")];
        assign_subagent_entry_avatars(&mut order_ba);
        assert_eq!(order_ab[0].avatar_slug, order_ba[1].avatar_slug);
        assert_eq!(order_ab[1].avatar_slug, order_ba[0].avatar_slug);
        assert_ne!(order_ab[0].avatar_slug, order_ab[1].avatar_slug);
    }

    #[test]
    fn stage_stall_level_uses_unified_30s_and_90s_thresholds() {
        let now = 200_000;
        assert_eq!(
            compute_stage_stall_level(false, false, Some(now - 100_000), Some(now - 100_000), now),
            StageStallLevel::None
        );
        assert_eq!(
            compute_stage_stall_level(true, true, Some(now - 100_000), Some(now - 100_000), now),
            StageStallLevel::None
        );
        assert_eq!(
            compute_stage_stall_level(true, false, Some(now - 29_999), Some(now - 29_999), now),
            StageStallLevel::None
        );
        assert_eq!(
            compute_stage_stall_level(true, false, Some(now - 30_000), Some(now - 30_000), now),
            StageStallLevel::Soft
        );
        assert_eq!(
            compute_stage_stall_level(true, false, Some(now - 90_000), Some(now - 90_000), now),
            StageStallLevel::Hard
        );
        // Active thinking pings keep latest_activity fresh while visible progress lags >= 90s.
        assert_eq!(
            compute_stage_stall_level(true, false, Some(now - 1_000), Some(now - 95_000), now),
            StageStallLevel::Hard
        );
    }

    #[test]
    fn managed_subagents_with_pending_async_work_stay_running_in_session_insights() {
        use orbit_protocol::AgentStatus;
        let mk_card = |agent_id: &str,
                       parent_id: Option<&str>,
                       status: AgentStatus,
                       status_label: &str| AgentCardView {
            agent_id: agent_id.into(),
            workspace_id: "ws_1".into(),
            cwd: "/repo".into(),
            title: agent_id.into(),
            provider: orbit_protocol::ProviderKind::ClaudeCode,
            provider_label: "Claude Code".into(),
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::AcceptEdits,
            status,
            status_label: status_label.into(),
            is_running: false,
            is_foreground_running: false,
            is_background_waiting: false,
            supports_fast_mode: false,
            has_background_tasks: false,
            has_armed_timers: false,
            has_running_subagents: false,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            is_awaiting_permission: false,
            parent_agent_id: parent_id.map(ToOwned::to_owned),
            parent_host_id: None,
            profile_id: None,
            background: false,
            auto_archive: false,
            attention: orbit_protocol::AttentionState::None,
            archived_at_rfc3339: None,
            labels: std::collections::HashMap::new(),
            latest_seq: 12,
            created_at_rfc3339: None,
            last_human_prompt_at_rfc3339: None,
            updated_at_rfc3339: "2026-12-03T00:00:00Z".into(),
            is_pinned: false,
            seen_seq: 0,
            read_seq: 0,
            is_unread: false,
            queued_prompts: Vec::new(),
            rejected_queue_ids: Vec::new(),
            handle: None,
            cluster_suggestion: None,
            worktree_branch: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
        };

        let mut parent = mk_card("ag_parent", None, AgentStatus::Idle, "Idle");
        parent.has_running_subagents = true;
        parent.has_pending_async_work = true;

        let mut bg_child = mk_card(
            "ag_child_bg",
            Some("ag_parent"),
            AgentStatus::AutonomousWakeup {
                turn_id: "t_bg".into(),
                source: "waiting:cargo test fail_fast".into(),
            },
            "Waiting (cargo test fail_fast)",
        );
        bg_child.is_background_waiting = true;
        bg_child.has_background_tasks = true;
        bg_child.has_pending_async_work = true;

        let mut timer_child = mk_card(
            "ag_child_timer",
            Some("ag_parent"),
            AgentStatus::Idle,
            "Idle",
        );
        timer_child.has_armed_timers = true;
        timer_child.has_pending_async_work = true;

        let mut grace_child = mk_card(
            "ag_child_grace",
            Some("ag_parent"),
            AgentStatus::Idle,
            "Idle",
        );
        grace_child.has_pending_async_work = true;

        let mut err_timer_child = mk_card(
            "ag_child_err",
            Some("ag_parent"),
            AgentStatus::Error {
                message: "boom".into(),
                recoverable: true,
            },
            "Error",
        );
        err_timer_child.has_armed_timers = true;

        let settled_child = mk_card(
            "ag_child_done",
            Some("ag_parent"),
            AgentStatus::Idle,
            "Idle",
        );

        let host_agents = vec![
            parent.clone(),
            bg_child,
            timer_child,
            grace_child,
            err_timer_child,
            settled_child,
        ];
        let mut insights = derive_session_insights_borrowed::<TimelineItemView>(
            &[],
            Some(&parent.cwd),
            Some(&parent),
            &host_agents,
            &[],
        );
        let fleet_nodes: Vec<FleetAgentNodeRef> = host_agents
            .iter()
            .cloned()
            .map(|agent| FleetAgentNodeRef {
                host_id: "h1".into(),
                host_name: "Host 1".into(),
                agent,
            })
            .collect();
        insights.apply_fleet_subagent_lineage("h1", "ag_parent", "Parent", &fleet_nodes);

        let by_id: std::collections::HashMap<String, ToolCallStatus> = insights
            .subagents
            .into_iter()
            .map(|s| (s.id, s.status))
            .collect();
        assert_eq!(by_id.get("ag_child_bg"), Some(&ToolCallStatus::Running));
        assert_eq!(by_id.get("ag_child_timer"), Some(&ToolCallStatus::Running));
        assert_eq!(by_id.get("ag_child_grace"), Some(&ToolCallStatus::Running));
        assert_eq!(by_id.get("ag_child_err"), Some(&ToolCallStatus::Failed));
        assert_eq!(by_id.get("ag_child_done"), Some(&ToolCallStatus::Completed));
    }

    #[test]
    fn duplicate_call_id_upgrade_and_timer_waiting_parent_settle_unbound_subagents() {
        let mut parent = AgentCardView {
            agent_id: "ag_parent".into(),
            workspace_id: "ws_1".into(),
            cwd: "/repo".into(),
            title: "Parent".into(),
            provider: orbit_protocol::ProviderKind::Antigravity,
            provider_label: "Antigravity".into(),
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::Default,
            status: orbit_protocol::AgentStatus::AutonomousWakeup {
                turn_id: "bgwait_timer".into(),
                source: "waiting:1 timer".into(),
            },
            status_label: "Waiting".into(),
            is_running: true,
            is_foreground_running: false,
            is_background_waiting: true,
            supports_fast_mode: false,
            has_background_tasks: false,
            has_armed_timers: true,
            has_running_subagents: false,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            is_awaiting_permission: false,
            parent_agent_id: None,
            parent_host_id: None,
            profile_id: None,
            background: false,
            auto_archive: false,
            attention: orbit_protocol::AttentionState::None,
            archived_at_rfc3339: None,
            labels: std::collections::HashMap::new(),
            latest_seq: 10,
            created_at_rfc3339: None,
            last_human_prompt_at_rfc3339: None,
            updated_at_rfc3339: "2026-01-01T00:00:00Z".into(),
            is_pinned: false,
            seen_seq: 0,
            read_seq: 0,
            is_unread: false,
            queued_prompts: Vec::new(),
            rejected_queue_ids: Vec::new(),
            handle: None,
            cluster_suggestion: None,
            worktree_branch: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
        };
        let child_archived = AgentCardView {
            agent_id: "ag_r2".into(),
            status: orbit_protocol::AgentStatus::Idle,
            status_label: "Idle".into(),
            is_running: false,
            is_background_waiting: false,
            has_armed_timers: false,
            parent_agent_id: Some("ag_parent".into()),
            archived_at_rfc3339: Some("2026-01-01T00:01:00Z".into()),
            ..parent.clone()
        };
        let mut t1 = make_tool(
            1,
            ToolCallStatus::Running,
            "Debate R2",
            ToolCallDetail::Subagent {
                role: "Codex Debate R2".into(),
                prompt_preview: "Run R2".into(),
                child_agent_id: None,
            },
            Vec::new(),
            1_000,
        );
        if let TimelineItemView::ToolCall {
            ref mut call_id, ..
        } = t1
        {
            *call_id = "call_r2".into();
        }
        let mut t2 = make_tool(
            2,
            ToolCallStatus::Completed,
            "Debate R2",
            ToolCallDetail::Subagent {
                role: "Codex Debate R2".into(),
                prompt_preview: "Run R2".into(),
                child_agent_id: Some("ag_r2".into()),
            },
            Vec::new(),
            2_000,
        );
        if let TimelineItemView::ToolCall {
            ref mut call_id, ..
        } = t2
        {
            *call_id = "call_r2".into();
        }
        let mut t_orphan = make_tool(
            3,
            ToolCallStatus::Running,
            "Ghost call",
            ToolCallDetail::Subagent {
                role: "Ghost".into(),
                prompt_preview: "Orphan".into(),
                child_agent_id: None,
            },
            Vec::new(),
            3_000,
        );
        if let TimelineItemView::ToolCall {
            ref mut call_id, ..
        } = t_orphan
        {
            *call_id = "call_orphan".into();
        }
        let norm_items = vec![t1, t2, t_orphan];

        let mut insights = derive_session_insights_borrowed::<TimelineItemView>(
            &norm_items,
            Some("/repo"),
            Some(&parent),
            &[parent.clone(), child_archived.clone()],
            &[],
        );
        // Duplicate call_r2 collapsed to 1 entry + orphan `call_orphan` settled to Completed
        assert_eq!(insights.subagents.len(), 2);
        assert!(
            insights
                .subagents
                .iter()
                .all(|s| s.status == ToolCallStatus::Completed)
        );

        parent.has_running_subagents = false;
        let fleet_nodes = vec![
            FleetAgentNodeRef {
                host_id: "h1".into(),
                host_name: "Host".into(),
                agent: parent.clone(),
            },
            FleetAgentNodeRef {
                host_id: "h1".into(),
                host_name: "Host".into(),
                agent: child_archived,
            },
        ];
        insights.apply_fleet_subagent_lineage("h1", "ag_parent", "Parent", &fleet_nodes);
        assert!(
            insights
                .subagents
                .iter()
                .all(|s| s.status != ToolCallStatus::Running)
        );
    }

    #[test]
    fn barrier_wait_step_descriptor_and_turn_fold_hint() {
        let single = make_tool(
            1,
            ToolCallStatus::Running,
            "Orbit agent",
            ToolCallDetail::Generic {
                tool_name: "mcp__orbit__orbit_agent".into(),
                arguments_json: r#"{"action":"wait","agent_ids":["ag_1"]}"#.into(),
            },
            Vec::new(),
            1_000,
        );
        let desc_single = describe_tool_step(&single, None).expect("descriptor");
        assert_eq!(desc_single.verb, "Waiting for subagent");
        assert_eq!(desc_single.icon_kind, ToolIconKind::Subagent);

        let multi = make_tool(
            2,
            ToolCallStatus::Completed,
            "Orbit agent",
            ToolCallDetail::Generic {
                tool_name: "mcp__orbit__orbit_agent".into(),
                arguments_json: r#"{"action":"wait","agent_ids":["ag_1","ag_2","ag_3"]}"#.into(),
            },
            Vec::new(),
            2_000,
        );
        let desc_multi = describe_tool_step(&multi, None).expect("descriptor");
        assert_eq!(desc_multi.verb, "Waited for 3 subagents");
        assert_eq!(desc_multi.icon_kind, ToolIconKind::Subagent);

        let turn = vec![
            make_simple_prompt(1, "Analyze in parallel"),
            multi,
            TimelineItemView::AssistantMessage {
                seq: 3,
                turn_id: None,
                item_id: "am_3".into(),
                text: "All 3 workers agreed on the plan.".into(),
                blocks: Vec::new(),
                streaming: false,
                timestamp_ms: Some(3_000),
            },
        ];
        let (turns, _, _, _) = process_timeline_for_stage(&turn, Some("/repo"));
        assert!(
            turns[0]
                .fold_hint
                .as_ref()
                .expect("fold hint")
                .is_worked_only_foldable
        );
    }

    #[test]
    fn trailing_activity_started_at_ms_never_anchors_to_19h_old_tail_slice_or_prior_wakeup() {
        let t_19h_ago = 1_700_000_000_000i64;
        let t_now = t_19h_ago + 19 * 3600 * 1000 + 25 * 60 * 1000;

        // 1. Tail-window sliced turn (NO user_prompt / agent_message opener): first body item is
        //    19h ago, latest reply is now -> trailing_activity_started_at_ms MUST anchor to `t_now`,
        //    NOT `t_19h_ago`!
        let sliced_items = vec![
            TimelineItemView::AssistantMessage {
                seq: 500,
                turn_id: Some("t_old".into()),
                item_id: "am_old".into(),
                text: "19 hours ago".into(),
                blocks: Vec::new(),
                streaming: false,
                timestamp_ms: Some(t_19h_ago),
            },
            TimelineItemView::AssistantMessage {
                seq: 800,
                turn_id: Some("t_now".into()),
                item_id: "am_now".into(),
                text: "Latest patrol report".into(),
                blocks: Vec::new(),
                streaming: false,
                timestamp_ms: Some(t_now),
            },
        ];
        let (sliced_turns, _, _, _) = process_timeline_for_stage(&sliced_items, Some("/repo"));
        assert_eq!(sliced_turns.len(), 1);
        assert_eq!(sliced_turns[0].started_at_ms, Some(t_19h_ago));
        assert_eq!(
            sliced_turns[0].trailing_activity_started_at_ms,
            Some(t_now),
            "tail-sliced turn without prompt opener MUST NOT anchor trailing Thinking… to 19h-old first item"
        );

        // 2. Prompted turn with prior settled reply -> trailing anchor advances to latest activity.
        let mut p1 = make_simple_prompt(1, "Start patrol");
        if let TimelineItemView::UserPrompt {
            ref mut timestamp_ms,
            ..
        } = p1
        {
            *timestamp_ms = Some(t_19h_ago);
        }
        let multi_reply = vec![
            p1,
            TimelineItemView::AssistantMessage {
                seq: 2,
                turn_id: Some("t1".into()),
                item_id: "am_1".into(),
                text: "First update".into(),
                blocks: Vec::new(),
                streaming: false,
                timestamp_ms: Some(t_now),
            },
        ];
        let (multi_turns, _, _, _) = process_timeline_for_stage(&multi_reply, Some("/repo"));
        assert_eq!(multi_turns[0].trailing_activity_started_at_ms, Some(t_now));

        // 3. Clean fresh prompt turn (no prior settled reply/wakeup) -> preserves exact prompt start!
        let mut p_fresh = make_simple_prompt(1, "Analyze now");
        if let TimelineItemView::UserPrompt {
            ref mut timestamp_ms,
            ..
        } = p_fresh
        {
            *timestamp_ms = Some(t_now);
        }
        let fresh_prompt = vec![p_fresh];
        let (fresh_turns, _, _, _) = process_timeline_for_stage(&fresh_prompt, Some("/repo"));
        assert_eq!(fresh_turns[0].trailing_activity_started_at_ms, Some(t_now));
    }
}
