//! HarmonyOS 1:1 mobile parity UniFFI exports (`WS-CORE` / `H-62`).
//!
//! Exposes the remaining `orbit-client-core` Stage, Composer, Personal Agent,
//! Workspace v2 / Dev Scripts, Tools (Files/Git/Terminal/Board/Schedules),
//! Settings Tier-2, and generalized agent-update capabilities to Swift & Kotlin.

use std::collections::HashMap;

use orbit_client_core::contract::{
    AgentStagePrependRequest, MAX_GIT_DISCARD_PATHS, RewindPreviewFileView, RewindPreviewView,
    WorkspaceBoardUpdateOutcome, validate_git_discard_path as core_validate_git_discard_path,
};
use orbit_client_core::personal_agent::{
    BriefingAgentRef, BriefingCounts, BriefingDecision, BriefingDecisionKind, BriefingGoalSnapshot,
    BriefingHost, BriefingMission, BriefingMissionState, BriefingSinceLastVisit, BriefingWaitItem,
    BriefingWaitKind, BriefingWorker, BriefingWorkerState, PersonalAgentBriefingView,
};
use orbit_client_core::render::{
    HighlightedCodeView, MAX_WORKSPACE_HIGHLIGHT_LINES, TerminalScreenDeltaView,
    highlight_workspace_code_capped_with_plain_lines,
};
use orbit_client_core::stage::AgentStagePrependDeltaView;
use orbit_protocol::{
    ActiveTurnBehavior, ContextOccupancyBreakdown, ContextSegment, ControlOperationItemView,
    ControlOperationStatusView, ExternalMcpServerRecord, GitMutationOutcome, GitPushResult,
    InstalledPluginView, ManagedSkillRecord, McpProbeResult, McpServerScope, McpToolSummary,
    McpTransportKind, MemoryCategory, MemoryStatus, OrbitPluginCapabilities, OrbitPluginManifest,
    OrbitPluginMcpOp, OrbitPluginUiSlot, OrbitPluginUiSlotDecl, PersonalAgentActivityEntry,
    ProjectMemoryItem, QuotaDepletionForecast, RewindCheckpointKind, RouterRecommendation,
    SandboxMode, SandboxPolicy, SkillSource, UsageDailyPoint, UsageInsightsSnapshot,
    UsageModelBreakdown, UsageProjectBreakdown, WorkspaceIsolation, WorktreeCreateMode,
};

use super::{
    FfiAgentCard, FfiDiffFile, FfiGitReview, FfiHighlightedLine, FfiOrbitError,
    FfiPendingPlanApproval, FfiPromptBadge, FfiProviderKind, FfiReasoningEffort,
    FfiSessionInsights, FfiSessionMode, FfiStageTurn, FfiTerminalRow, FfiTimelineItem,
    FfiWorkspaceBoardSnapshot, OrbitMobileCore,
};

// ---------------------------------------------------------------------------
// Validation & Clamping Helpers
// ---------------------------------------------------------------------------

const TERMINAL_MIN_SLOT: u8 = 1;
const TERMINAL_MAX_SLOT: u8 = 250;
const TERMINAL_MIN_COLS: u16 = 20;
const TERMINAL_MAX_COLS: u16 = 500;
const TERMINAL_MIN_ROWS: u16 = 4;
const TERMINAL_MAX_ROWS: u16 = 200;

fn clamp_terminal_slot(slot: u8) -> u8 {
    slot.clamp(TERMINAL_MIN_SLOT, TERMINAL_MAX_SLOT)
}

fn clamp_terminal_cols(cols: u16) -> u16 {
    cols.clamp(TERMINAL_MIN_COLS, TERMINAL_MAX_COLS)
}

fn clamp_terminal_rows(rows: u16) -> u16 {
    rows.clamp(TERMINAL_MIN_ROWS, TERMINAL_MAX_ROWS)
}

pub(crate) fn normalize_required_id(value: &str, field: &str) -> Result<String, FfiOrbitError> {
    if value.contains('\0') {
        return Err(FfiOrbitError::Core {
            detail: format!("{field} cannot contain NUL bytes"),
        });
    }
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err(FfiOrbitError::Core {
            detail: format!("{field} cannot be empty"),
        });
    }
    Ok(trimmed.to_string())
}

/// Validates a required filesystem path argument while preserving meaningful
/// leading/trailing spaces and rejecting NUL bytes.
pub(crate) fn validate_required_path(value: &str, field: &str) -> Result<String, FfiOrbitError> {
    if value.contains('\0') {
        return Err(FfiOrbitError::Core {
            detail: format!("{field} cannot contain NUL bytes"),
        });
    }
    if value.trim().is_empty() {
        return Err(FfiOrbitError::Core {
            detail: format!("{field} cannot be empty"),
        });
    }
    Ok(value.to_string())
}

/// Filters blank optional path values while rejecting NUL bytes and preserving
/// meaningful whitespace on non-empty paths.
fn normalize_optional_path(
    value: Option<String>,
    field: &str,
) -> Result<Option<String>, FfiOrbitError> {
    match value {
        None => Ok(None),
        Some(raw) => {
            if raw.contains('\0') {
                return Err(FfiOrbitError::Core {
                    detail: format!("{field} cannot contain NUL bytes"),
                });
            }
            if raw.trim().is_empty() {
                Ok(None)
            } else {
                Ok(Some(raw))
            }
        }
    }
}

fn normalize_optional_trimmed(value: Option<String>) -> Option<String> {
    value
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

fn validate_git_discard_path(raw_path: &str) -> Result<(), FfiOrbitError> {
    core_validate_git_discard_path(raw_path).map_err(|detail| FfiOrbitError::Core { detail })
}

// ---------------------------------------------------------------------------
// Group 1: Stage & Composer DTOs
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiAgentStagePrependRequest {
    pub host_id: String,
    pub agent_id: String,
    pub since_revision: u64,
    #[uniffi(default = None)]
    pub since_aux_revision: Option<u64>,
    pub known_first_turn_key: String,
    pub known_second_turn_key: String,
    pub known_tail_turn_key: String,
    pub known_turn_count: u32,
    #[uniffi(default = None)]
    pub known_latest_seq: Option<u64>,
    #[uniffi(default = false)]
    pub omit_session_diffs: bool,
}

impl From<FfiAgentStagePrependRequest> for AgentStagePrependRequest {
    fn from(v: FfiAgentStagePrependRequest) -> Self {
        Self {
            host_id: v.host_id,
            agent_id: v.agent_id,
            since_revision: v.since_revision,
            since_aux_revision: v.since_aux_revision,
            known_first_turn_key: v.known_first_turn_key,
            known_second_turn_key: v.known_second_turn_key,
            known_tail_turn_key: v.known_tail_turn_key,
            known_turn_count: v.known_turn_count,
            known_latest_seq: v.known_latest_seq,
            omit_session_diffs: v.omit_session_diffs,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAgentStagePrependDelta {
    pub revision: u64,
    pub host_id: String,
    pub agent: Option<FfiAgentCard>,
    pub fallback_full: bool,
    pub replace_head_count: u32,
    pub prepended_turns: Vec<FfiStageTurn>,
    pub tail_replace_from_turn_index: u32,
    pub tail_changed_turns: Vec<FfiStageTurn>,
    pub total_turn_count: u32,
    pub window_start_turn_index: u32,
    pub has_older_turns: bool,
    pub has_older_history: bool,
    pub oldest_loaded_seq: u64,
    pub latest_seq: u64,
    pub aux_revision: u64,
    pub aux_unchanged: bool,
    pub pending_permissions: Vec<FfiTimelineItem>,
    pub pending_questions: Vec<FfiTimelineItem>,
    pub pending_plan_approval: Option<FfiPendingPlanApproval>,
    pub session_turn_diffs: Vec<FfiDiffFile>,
    pub insights: FfiSessionInsights,
    pub active_turn_key: Option<String>,
}

impl From<AgentStagePrependDeltaView> for FfiAgentStagePrependDelta {
    fn from(v: AgentStagePrependDeltaView) -> Self {
        Self {
            revision: v.revision,
            host_id: v.host_id,
            agent: v.agent.map(Into::into),
            fallback_full: v.fallback_full,
            replace_head_count: v.replace_head_count,
            prepended_turns: v.prepended_turns.into_iter().map(Into::into).collect(),
            tail_replace_from_turn_index: v.tail_replace_from_turn_index,
            tail_changed_turns: v.tail_changed_turns.into_iter().map(Into::into).collect(),
            total_turn_count: v.total_turn_count,
            window_start_turn_index: v.window_start_turn_index,
            has_older_turns: v.has_older_turns,
            has_older_history: v.has_older_history,
            oldest_loaded_seq: v.oldest_loaded_seq,
            latest_seq: v.latest_seq,
            aux_revision: v.aux_revision,
            aux_unchanged: v.aux_unchanged,
            pending_permissions: v.pending_permissions.into_iter().map(Into::into).collect(),
            pending_questions: v.pending_questions.into_iter().map(Into::into).collect(),
            pending_plan_approval: v.pending_plan_approval.map(Into::into),
            session_turn_diffs: v.session_turn_diffs.into_iter().map(Into::into).collect(),
            insights: v.insights.into(),
            active_turn_key: v.active_turn_key,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiContextSegment {
    pub category: String,
    pub label: String,
    pub tokens: u64,
    pub percent: f64,
}

impl From<ContextSegment> for FfiContextSegment {
    fn from(v: ContextSegment) -> Self {
        Self {
            category: v.category,
            label: v.label,
            tokens: v.tokens,
            percent: v.percent,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiContextOccupancyBreakdown {
    pub agent_id: String,
    pub model: String,
    pub context_window_tokens: u64,
    pub total_used_tokens: u64,
    pub occupancy_percent: f64,
    pub segments: Vec<FfiContextSegment>,
}

impl From<ContextOccupancyBreakdown> for FfiContextOccupancyBreakdown {
    fn from(v: ContextOccupancyBreakdown) -> Self {
        Self {
            agent_id: v.agent_id,
            model: v.model,
            context_window_tokens: v.context_window_tokens,
            total_used_tokens: v.total_used_tokens,
            occupancy_percent: v.occupancy_percent,
            segments: v.segments.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiActiveTurnBehavior {
    Steer,
    Queue,
    Interrupt,
}

impl From<FfiActiveTurnBehavior> for ActiveTurnBehavior {
    fn from(v: FfiActiveTurnBehavior) -> Self {
        match v {
            FfiActiveTurnBehavior::Steer => Self::Steer,
            FfiActiveTurnBehavior::Queue => Self::Queue,
            FfiActiveTurnBehavior::Interrupt => Self::Interrupt,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSendPromptWithBehaviorRequest {
    pub host_id: String,
    pub agent_id: String,
    pub prompt: String,
    #[uniffi(default = None)]
    pub display_prompt: Option<String>,
    #[uniffi(default = [])]
    pub badges: Vec<FfiPromptBadge>,
    pub behavior: FfiActiveTurnBehavior,
    #[uniffi(default = None)]
    pub message_id: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiRewindCheckpointKind {
    GitTree,
    RecordedDiffs,
    None,
}

impl From<RewindCheckpointKind> for FfiRewindCheckpointKind {
    fn from(v: RewindCheckpointKind) -> Self {
        match v {
            RewindCheckpointKind::GitTree => Self::GitTree,
            RewindCheckpointKind::RecordedDiffs => Self::RecordedDiffs,
            RewindCheckpointKind::None => Self::None,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRewindPreviewFile {
    pub path: String,
    pub action: String,
    pub additions: u32,
    pub deletions: u32,
    pub reverse_unified_diff: String,
    pub has_external_conflict: bool,
    pub diff_file: Option<FfiDiffFile>,
}

impl From<RewindPreviewFileView> for FfiRewindPreviewFile {
    fn from(v: RewindPreviewFileView) -> Self {
        Self {
            path: v.path,
            action: v.action,
            additions: v.additions,
            deletions: v.deletions,
            reverse_unified_diff: v.reverse_unified_diff,
            has_external_conflict: v.has_external_conflict,
            diff_file: v.diff_file.map(Into::into),
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRewindPreview {
    pub agent_id: String,
    pub to_seq: u64,
    pub checkpoint_kind: FfiRewindCheckpointKind,
    pub files: Vec<FfiRewindPreviewFile>,
    pub external_conflicts: Vec<String>,
}

impl From<RewindPreviewView> for FfiRewindPreview {
    fn from(v: RewindPreviewView) -> Self {
        Self {
            agent_id: v.agent_id,
            to_seq: v.to_seq,
            checkpoint_kind: v.checkpoint_kind.into(),
            files: v.files.into_iter().map(Into::into).collect(),
            external_conflicts: v.external_conflicts,
        }
    }
}

// ---------------------------------------------------------------------------
// Group 2: Personal Agent & Workspace v2 DTOs
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingAgentRef {
    pub host_id: String,
    pub host_name: String,
    pub agent_id: String,
    pub title: String,
    pub provider: FfiProviderKind,
    pub status_label: String,
    pub is_busy: bool,
    pub is_awaiting: bool,
}

impl From<BriefingAgentRef> for FfiBriefingAgentRef {
    fn from(v: BriefingAgentRef) -> Self {
        Self {
            host_id: v.host_id,
            host_name: v.host_name,
            agent_id: v.agent_id,
            title: v.title,
            provider: v.provider.into(),
            status_label: v.status_label,
            is_busy: v.is_busy,
            is_awaiting: v.is_awaiting,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBriefingDecisionKind {
    Plan,
    Permission,
    Awaiting,
    Error,
}

impl From<BriefingDecisionKind> for FfiBriefingDecisionKind {
    fn from(v: BriefingDecisionKind) -> Self {
        match v {
            BriefingDecisionKind::Plan => Self::Plan,
            BriefingDecisionKind::Permission => Self::Permission,
            BriefingDecisionKind::Awaiting => Self::Awaiting,
            BriefingDecisionKind::Error => Self::Error,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiRouterRecommendation {
    pub decision: String,
    pub reason: String,
    pub created_at_rfc3339: String,
}

impl From<RouterRecommendation> for FfiRouterRecommendation {
    fn from(v: RouterRecommendation) -> Self {
        Self {
            decision: v.decision,
            reason: v.reason,
            created_at_rfc3339: v.created_at.to_rfc3339(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingDecision {
    pub key: String,
    pub kind: FfiBriefingDecisionKind,
    pub host_id: String,
    pub host_name: String,
    pub agent_id: String,
    pub agent_title: String,
    pub request_id: Option<String>,
    pub summary: String,
    pub risk_level: Option<String>,
    pub human_only: bool,
    pub batch_eligible: bool,
    pub router_recommendation: Option<FfiRouterRecommendation>,
    pub dispatched_by_personal_agent: bool,
    pub updated_at_ms: i64,
}

impl From<BriefingDecision> for FfiBriefingDecision {
    fn from(v: BriefingDecision) -> Self {
        Self {
            key: v.key,
            kind: v.kind.into(),
            host_id: v.host_id,
            host_name: v.host_name,
            agent_id: v.agent_id,
            agent_title: v.agent_title,
            request_id: v.request_id,
            summary: v.summary,
            risk_level: v.risk_level,
            human_only: v.human_only,
            batch_eligible: v.batch_eligible,
            router_recommendation: v.router_recommendation.map(Into::into),
            dispatched_by_personal_agent: v.dispatched_by_personal_agent,
            updated_at_ms: v.updated_at_ms,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBriefingWorkerState {
    Running,
    Awaiting,
    Error,
    Done,
    Idle,
}

impl From<BriefingWorkerState> for FfiBriefingWorkerState {
    fn from(v: BriefingWorkerState) -> Self {
        match v {
            BriefingWorkerState::Running => Self::Running,
            BriefingWorkerState::Awaiting => Self::Awaiting,
            BriefingWorkerState::Error => Self::Error,
            BriefingWorkerState::Done => Self::Done,
            BriefingWorkerState::Idle => Self::Idle,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingWorker {
    pub host_id: String,
    pub host_name: String,
    pub agent_id: String,
    pub title: String,
    pub provider: FfiProviderKind,
    pub state: FfiBriefingWorkerState,
    pub step_preview: String,
    pub worktree_branch: Option<String>,
    pub updated_at_ms: i64,
}

impl From<BriefingWorker> for FfiBriefingWorker {
    fn from(v: BriefingWorker) -> Self {
        Self {
            host_id: v.host_id,
            host_name: v.host_name,
            agent_id: v.agent_id,
            title: v.title,
            provider: v.provider.into(),
            state: v.state.into(),
            step_preview: v.step_preview,
            worktree_branch: v.worktree_branch,
            updated_at_ms: v.updated_at_ms,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBriefingMissionState {
    Running,
    Awaiting,
    Error,
    Done,
}

impl From<BriefingMissionState> for FfiBriefingMissionState {
    fn from(v: BriefingMissionState) -> Self {
        match v {
            BriefingMissionState::Running => Self::Running,
            BriefingMissionState::Awaiting => Self::Awaiting,
            BriefingMissionState::Error => Self::Error,
            BriefingMissionState::Done => Self::Done,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingMission {
    pub key: String,
    pub root: FfiBriefingWorker,
    pub workers: Vec<FfiBriefingWorker>,
    pub host_names: Vec<String>,
    pub done: u32,
    pub total: u32,
    pub state: FfiBriefingMissionState,
    pub updated_at_ms: i64,
}

impl From<BriefingMission> for FfiBriefingMission {
    fn from(v: BriefingMission) -> Self {
        Self {
            key: v.key,
            root: v.root.into(),
            workers: v.workers.into_iter().map(Into::into).collect(),
            host_names: v.host_names,
            done: v.done,
            total: v.total,
            state: v.state.into(),
            updated_at_ms: v.updated_at_ms,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBriefingWaitKind {
    Timer,
    Goal,
    Background,
}

impl From<BriefingWaitKind> for FfiBriefingWaitKind {
    fn from(v: BriefingWaitKind) -> Self {
        match v {
            BriefingWaitKind::Timer => Self::Timer,
            BriefingWaitKind::Goal => Self::Goal,
            BriefingWaitKind::Background => Self::Background,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingWaitItem {
    pub key: String,
    pub kind: FfiBriefingWaitKind,
    pub host_id: String,
    pub agent_id: String,
    pub title: String,
    pub detail: String,
    pub due_at_ms: Option<i64>,
}

impl From<BriefingWaitItem> for FfiBriefingWaitItem {
    fn from(v: BriefingWaitItem) -> Self {
        Self {
            key: v.key,
            kind: v.kind.into(),
            host_id: v.host_id,
            agent_id: v.agent_id,
            title: v.title,
            detail: v.detail,
            due_at_ms: v.due_at_ms,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingHost {
    pub host_id: String,
    pub name: String,
    pub online: bool,
    pub is_personal_agent_host: bool,
}

impl From<BriefingHost> for FfiBriefingHost {
    fn from(v: BriefingHost) -> Self {
        Self {
            host_id: v.host_id,
            name: v.name,
            online: v.online,
            is_personal_agent_host: v.is_personal_agent_host,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingCounts {
    pub needs_you: u32,
    pub running: u32,
    pub done_recent: u32,
    pub hosts_online: u32,
    pub hosts_total: u32,
}

impl From<BriefingCounts> for FfiBriefingCounts {
    fn from(v: BriefingCounts) -> Self {
        Self {
            needs_you: v.needs_you,
            running: v.running,
            done_recent: v.done_recent,
            hosts_online: v.hosts_online,
            hosts_total: v.hosts_total,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingSinceLastVisit {
    pub completed: u32,
    pub auto_handled: u32,
}

impl From<BriefingSinceLastVisit> for FfiBriefingSinceLastVisit {
    fn from(v: BriefingSinceLastVisit) -> Self {
        Self {
            completed: v.completed,
            auto_handled: v.auto_handled,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingGoalSnapshot {
    pub host_id: String,
    pub host_name: String,
    pub agent_id: String,
    pub goal_id: String,
    pub status: String,
    pub objective: String,
    pub updated_at_ms: i64,
}

impl From<BriefingGoalSnapshot> for FfiBriefingGoalSnapshot {
    fn from(v: BriefingGoalSnapshot) -> Self {
        Self {
            host_id: v.host_id,
            host_name: v.host_name,
            agent_id: v.agent_id,
            goal_id: v.goal_id,
            status: v.status,
            objective: v.objective,
            updated_at_ms: v.updated_at_ms,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPersonalAgentBriefing {
    pub personal_agent: Option<FfiBriefingAgentRef>,
    pub needs_you: Vec<FfiBriefingDecision>,
    pub missions: Vec<FfiBriefingMission>,
    pub other_active: Vec<FfiBriefingWorker>,
    pub waiting: Vec<FfiBriefingWaitItem>,
    pub hosts: Vec<FfiBriefingHost>,
    pub counts: FfiBriefingCounts,
    pub since_last_visit: FfiBriefingSinceLastVisit,
    pub goal_snapshots: Vec<FfiBriefingGoalSnapshot>,
}

impl From<PersonalAgentBriefingView> for FfiPersonalAgentBriefing {
    fn from(v: PersonalAgentBriefingView) -> Self {
        Self {
            personal_agent: v.personal_agent.map(Into::into),
            needs_you: v.needs_you.into_iter().map(Into::into).collect(),
            missions: v.missions.into_iter().map(Into::into).collect(),
            other_active: v.other_active.into_iter().map(Into::into).collect(),
            waiting: v.waiting.into_iter().map(Into::into).collect(),
            hosts: v.hosts.into_iter().map(Into::into).collect(),
            counts: v.counts.into(),
            since_last_visit: v.since_last_visit.into(),
            goal_snapshots: v.goal_snapshots.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPersonalAgentActivityEntry {
    pub seq: u64,
    pub timestamp_ms: i64,
    pub actor: String,
    pub decision: String,
    pub host_id: Option<String>,
    pub agent_id: Option<String>,
    pub agent_title: String,
    pub summary: String,
    pub risk_level: Option<String>,
    pub reason: String,
    pub request_id: Option<String>,
}

impl From<PersonalAgentActivityEntry> for FfiPersonalAgentActivityEntry {
    fn from(v: PersonalAgentActivityEntry) -> Self {
        Self {
            seq: v.seq,
            timestamp_ms: v.timestamp_ms,
            actor: v.actor,
            decision: v.decision,
            host_id: v.host_id,
            agent_id: v.agent_id,
            agent_title: v.agent_title,
            summary: v.summary,
            risk_level: v.risk_level,
            reason: v.reason,
            request_id: v.request_id,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorkspaceIsolation {
    Local,
    Worktree,
}

impl From<FfiWorkspaceIsolation> for WorkspaceIsolation {
    fn from(v: FfiWorkspaceIsolation) -> Self {
        match v {
            FfiWorkspaceIsolation::Local => Self::Local,
            FfiWorkspaceIsolation::Worktree => Self::Worktree,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorktreeCreateMode {
    BranchOff,
    CheckoutBranch,
    CheckoutPr,
}

impl From<FfiWorktreeCreateMode> for WorktreeCreateMode {
    fn from(v: FfiWorktreeCreateMode) -> Self {
        match v {
            FfiWorktreeCreateMode::BranchOff => Self::BranchOff,
            FfiWorktreeCreateMode::CheckoutBranch => Self::CheckoutBranch,
            FfiWorktreeCreateMode::CheckoutPr => Self::CheckoutPr,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiCreateWorkspaceV2Request {
    pub host_id: String,
    pub source_cwd: String,
    #[uniffi(default = None)]
    pub title: Option<String>,
    pub isolation: FfiWorkspaceIsolation,
    pub worktree_mode: FfiWorktreeCreateMode,
    #[uniffi(default = None)]
    pub worktree_branch: Option<String>,
    #[uniffi(default = None)]
    pub base_ref: Option<String>,
    #[uniffi(default = None)]
    pub pr_number: Option<u32>,
}

// ---------------------------------------------------------------------------
// Group 3: Tools (Files / Git / Terminal / Board / Automations) DTOs
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiHighlightWorkspaceCodeRequest {
    pub language: String,
    pub code: String,
    #[uniffi(default = None)]
    pub max_lines: Option<u32>,
    #[uniffi(default = [])]
    pub plain_line_numbers: Vec<u32>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiHighlightedCode {
    pub language: String,
    pub lines: Vec<FfiHighlightedLine>,
    pub total_lines: u32,
    pub total_lines_exact: bool,
    pub truncated: bool,
}

impl From<HighlightedCodeView> for FfiHighlightedCode {
    fn from(v: HighlightedCodeView) -> Self {
        Self {
            language: v.language,
            lines: v.lines.into_iter().map(Into::into).collect(),
            total_lines: v.total_lines,
            total_lines_exact: v.total_lines_exact,
            truncated: v.truncated,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTerminalScreenDelta {
    pub revision: u64,
    pub slot: u8,
    pub reset: bool,
    pub cols: u16,
    pub rows: u16,
    pub cursor_row: u16,
    pub cursor_col: u16,
    pub changed_rows: Vec<FfiTerminalRow>,
    pub scrollback_lines: Option<Vec<String>>,
}

impl From<TerminalScreenDeltaView> for FfiTerminalScreenDelta {
    fn from(v: TerminalScreenDeltaView) -> Self {
        Self {
            revision: v.revision,
            slot: v.slot,
            reset: v.reset,
            cols: v.cols,
            rows: v.rows,
            cursor_row: v.cursor_row,
            cursor_col: v.cursor_col,
            changed_rows: v.changed_rows.into_iter().map(Into::into).collect(),
            scrollback_lines: v.scrollback_lines,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiUpdateWorkspaceBoardCasRequest {
    pub host_id: String,
    pub workspace_id: String,
    pub content: String,
    #[uniffi(default = None)]
    pub section: Option<String>,
    #[uniffi(default = None)]
    pub expected_revision: Option<u64>,
    #[uniffi(default = None)]
    pub updated_by: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkspaceBoardUpdateOutcome {
    pub ok: bool,
    pub conflict: bool,
    pub board: FfiWorkspaceBoardSnapshot,
}

impl From<WorkspaceBoardUpdateOutcome> for FfiWorkspaceBoardUpdateOutcome {
    fn from(v: WorkspaceBoardUpdateOutcome) -> Self {
        Self {
            ok: v.ok,
            conflict: v.conflict,
            board: v.board.into(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiUpdateScheduleRequest {
    pub host_id: String,
    pub schedule_id: String,
    #[uniffi(default = None)]
    pub name: Option<String>,
    #[uniffi(default = None)]
    pub cron_expr: Option<String>,
    #[uniffi(default = None)]
    pub timezone: Option<String>,
    #[uniffi(default = None)]
    pub prompt: Option<String>,
    #[uniffi(default = None)]
    pub max_runs: Option<u32>,
    #[uniffi(default = None)]
    pub archive_on_finish: Option<bool>,
}

// ---------------------------------------------------------------------------
// Group 4: Settings Tier-2 DTOs
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSandboxMode {
    Off,
    WorkspaceWrite,
    StrictReadOnly,
}

impl From<SandboxMode> for FfiSandboxMode {
    fn from(v: SandboxMode) -> Self {
        match v {
            SandboxMode::Off => Self::Off,
            SandboxMode::WorkspaceWrite => Self::WorkspaceWrite,
            SandboxMode::StrictReadOnly => Self::StrictReadOnly,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSandboxPolicy {
    pub mode: FfiSandboxMode,
    pub writable_roots: Vec<String>,
    pub denied_read_paths: Vec<String>,
    pub allow_network: bool,
    pub allowed_domains: Vec<String>,
    pub denied_domains: Vec<String>,
}

impl From<SandboxPolicy> for FfiSandboxPolicy {
    fn from(v: SandboxPolicy) -> Self {
        Self {
            mode: v.mode.into(),
            writable_roots: v.writable_roots,
            denied_read_paths: v.denied_read_paths,
            allow_network: v.allow_network,
            allowed_domains: v.allowed_domains,
            denied_domains: v.denied_domains,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiUsageDailyPoint {
    pub date: String,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cost_usd: f64,
    pub turns: u32,
}

impl From<UsageDailyPoint> for FfiUsageDailyPoint {
    fn from(v: UsageDailyPoint) -> Self {
        Self {
            date: v.date,
            input_tokens: v.input_tokens,
            output_tokens: v.output_tokens,
            cache_read_tokens: v.cache_read_tokens,
            cost_usd: v.cost_usd,
            turns: v.turns,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiUsageModelBreakdown {
    pub provider: String,
    pub model: String,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cost_usd: f64,
    pub turns: u32,
}

impl From<UsageModelBreakdown> for FfiUsageModelBreakdown {
    fn from(v: UsageModelBreakdown) -> Self {
        Self {
            provider: v.provider,
            model: v.model,
            input_tokens: v.input_tokens,
            output_tokens: v.output_tokens,
            cache_read_tokens: v.cache_read_tokens,
            cost_usd: v.cost_usd,
            turns: v.turns,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiUsageProjectBreakdown {
    pub workspace_cwd: String,
    pub cost_usd: f64,
    pub total_tokens: u64,
    pub turns: u32,
}

impl From<UsageProjectBreakdown> for FfiUsageProjectBreakdown {
    fn from(v: UsageProjectBreakdown) -> Self {
        Self {
            workspace_cwd: v.workspace_cwd,
            cost_usd: v.cost_usd,
            total_tokens: v.total_tokens,
            turns: v.turns,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiQuotaDepletionForecast {
    pub provider: String,
    pub window_label: String,
    pub remaining_percent: f64,
    pub burn_rate_pct_per_hour: f64,
    pub estimated_depletion_secs: Option<u64>,
    pub resets_in_secs: Option<u64>,
    pub likely_to_exhaust_before_reset: bool,
}

impl From<QuotaDepletionForecast> for FfiQuotaDepletionForecast {
    fn from(v: QuotaDepletionForecast) -> Self {
        Self {
            provider: v.provider,
            window_label: v.window_label,
            remaining_percent: v.remaining_percent,
            burn_rate_pct_per_hour: v.burn_rate_pct_per_hour,
            estimated_depletion_secs: v.estimated_depletion_secs,
            resets_in_secs: v.resets_in_secs,
            likely_to_exhaust_before_reset: v.likely_to_exhaust_before_reset,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiUsageInsightsSnapshot {
    pub days: u32,
    pub total_cost_usd: f64,
    pub total_cache_savings_usd: f64,
    pub total_input_tokens: u64,
    pub total_output_tokens: u64,
    pub total_cache_read_tokens: u64,
    pub total_turns: u32,
    pub daily: Vec<FfiUsageDailyPoint>,
    pub by_model: Vec<FfiUsageModelBreakdown>,
    pub by_project: Vec<FfiUsageProjectBreakdown>,
    pub forecasts: Vec<FfiQuotaDepletionForecast>,
}

impl From<UsageInsightsSnapshot> for FfiUsageInsightsSnapshot {
    fn from(v: UsageInsightsSnapshot) -> Self {
        Self {
            days: v.days,
            total_cost_usd: v.total_cost_usd,
            total_cache_savings_usd: v.total_cache_savings_usd,
            total_input_tokens: v.total_input_tokens,
            total_output_tokens: v.total_output_tokens,
            total_cache_read_tokens: v.total_cache_read_tokens,
            total_turns: v.total_turns,
            daily: v.daily.into_iter().map(Into::into).collect(),
            by_model: v.by_model.into_iter().map(Into::into).collect(),
            by_project: v.by_project.into_iter().map(Into::into).collect(),
            forecasts: v.forecasts.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiControlOperationItem {
    pub item_index: u32,
    pub method: String,
    pub field: String,
    pub target_value: String,
    pub rpc_id: String,
    pub rpc_id_num: i64,
    pub status: String,
    pub error: Option<String>,
    pub resolved_at_shim_seq: u64,
}

impl From<ControlOperationItemView> for FfiControlOperationItem {
    fn from(v: ControlOperationItemView) -> Self {
        Self {
            item_index: v.item_index,
            method: v.method,
            field: v.field,
            target_value: v.target_value,
            rpc_id: v.rpc_id,
            rpc_id_num: v.rpc_id_num,
            status: v.status,
            error: v.error,
            resolved_at_shim_seq: v.resolved_at_shim_seq,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiControlOperationStatus {
    pub found: bool,
    pub op_id: String,
    pub agent_id: Option<String>,
    pub aggregate_status: String,
    pub error: Option<String>,
    pub items: Vec<FfiControlOperationItem>,
}

impl From<ControlOperationStatusView> for FfiControlOperationStatus {
    fn from(v: ControlOperationStatusView) -> Self {
        Self {
            found: v.found,
            op_id: v.op_id,
            agent_id: v.agent_id,
            aggregate_status: v.aggregate_status,
            error: v.error,
            items: v.items.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSkillSource {
    OrbitUser,
    OrbitProject,
    ClaudeUser,
    ClaudeProject,
    CodexUser,
    AntigravityUser,
    Builtin,
}

impl From<SkillSource> for FfiSkillSource {
    fn from(v: SkillSource) -> Self {
        match v {
            SkillSource::OrbitUser => Self::OrbitUser,
            SkillSource::OrbitProject => Self::OrbitProject,
            SkillSource::ClaudeUser => Self::ClaudeUser,
            SkillSource::ClaudeProject => Self::ClaudeProject,
            SkillSource::CodexUser => Self::CodexUser,
            SkillSource::AntigravityUser => Self::AntigravityUser,
            SkillSource::Builtin => Self::Builtin,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiManagedSkillRecord {
    pub id: String,
    pub slug: String,
    pub name: String,
    pub description: String,
    pub source: FfiSkillSource,
    pub path: String,
    pub enabled: bool,
    pub editable: bool,
    pub triggers: Vec<String>,
    pub allowed_tools: Vec<String>,
    pub has_scripts: bool,
    pub has_references: bool,
    pub approx_tokens: u32,
    pub updated_at_ms: u64,
    pub argument_hint: Option<String>,
    pub is_command: bool,
}

impl From<ManagedSkillRecord> for FfiManagedSkillRecord {
    fn from(v: ManagedSkillRecord) -> Self {
        Self {
            id: v.id,
            slug: v.slug,
            name: v.name,
            description: v.description,
            source: v.source.into(),
            path: v.path,
            enabled: v.enabled,
            editable: v.editable,
            triggers: v.triggers,
            allowed_tools: v.allowed_tools,
            has_scripts: v.has_scripts,
            has_references: v.has_references,
            approx_tokens: v.approx_tokens,
            updated_at_ms: v.updated_at_ms,
            argument_hint: v.argument_hint,
            is_command: v.is_command,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMcpServerScope {
    OrbitUser,
    ProjectDotMcp,
    ClaudeUser,
    CodexUser,
    AntigravityUser,
}

impl From<McpServerScope> for FfiMcpServerScope {
    fn from(v: McpServerScope) -> Self {
        match v {
            McpServerScope::OrbitUser => Self::OrbitUser,
            McpServerScope::ProjectDotMcp => Self::ProjectDotMcp,
            McpServerScope::ClaudeUser => Self::ClaudeUser,
            McpServerScope::CodexUser => Self::CodexUser,
            McpServerScope::AntigravityUser => Self::AntigravityUser,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMcpTransportKind {
    Stdio {
        command: String,
        args: Vec<String>,
    },
    StreamableHttp {
        url: String,
        header_keys: Vec<String>,
    },
}

impl From<McpTransportKind> for FfiMcpTransportKind {
    fn from(v: McpTransportKind) -> Self {
        match v {
            McpTransportKind::Stdio { command, args } => Self::Stdio { command, args },
            McpTransportKind::StreamableHttp { url, header_keys } => {
                Self::StreamableHttp { url, header_keys }
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiMcpToolSummary {
    pub name: String,
    pub description: String,
}

impl From<McpToolSummary> for FfiMcpToolSummary {
    fn from(v: McpToolSummary) -> Self {
        Self {
            name: v.name,
            description: v.description,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiMcpProbeResult {
    pub ok: bool,
    pub server_name: Option<String>,
    pub server_version: Option<String>,
    pub protocol_version: Option<String>,
    pub tools: Vec<FfiMcpToolSummary>,
    pub latency_ms: u64,
    pub error: Option<String>,
    pub probed_at_ms: u64,
}

impl From<McpProbeResult> for FfiMcpProbeResult {
    fn from(v: McpProbeResult) -> Self {
        Self {
            ok: v.ok,
            server_name: v.server_name,
            server_version: v.server_version,
            protocol_version: v.protocol_version,
            tools: v.tools.into_iter().map(Into::into).collect(),
            latency_ms: v.latency_ms,
            error: v.error,
            probed_at_ms: v.probed_at_ms,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiExternalMcpServerRecord {
    pub id: String,
    pub name: String,
    pub scope: FfiMcpServerScope,
    pub transport: FfiMcpTransportKind,
    pub env_keys: Vec<String>,
    pub masked_env: HashMap<String, String>,
    pub masked_headers: HashMap<String, String>,
    pub enabled: bool,
    pub editable: bool,
    pub source_path: String,
    pub last_probe: Option<FfiMcpProbeResult>,
}

impl From<ExternalMcpServerRecord> for FfiExternalMcpServerRecord {
    fn from(v: ExternalMcpServerRecord) -> Self {
        Self {
            id: v.id,
            name: v.name,
            scope: v.scope.into(),
            transport: v.transport.into(),
            env_keys: v.env_keys,
            masked_env: v.masked_env.into_iter().collect(),
            masked_headers: v.masked_headers.into_iter().collect(),
            enabled: v.enabled,
            editable: v.editable,
            source_path: v.source_path,
            last_probe: v.last_probe.map(Into::into),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOrbitPluginCapabilities {
    pub fs_read_globs: Vec<String>,
    pub http_domains: Vec<String>,
    pub hook_events: Vec<String>,
    pub max_fuel: Option<u64>,
    pub max_memory_bytes: Option<u32>,
}

impl From<OrbitPluginCapabilities> for FfiOrbitPluginCapabilities {
    fn from(v: OrbitPluginCapabilities) -> Self {
        Self {
            fs_read_globs: v.fs_read_globs,
            http_domains: v.http_domains,
            hook_events: v.hook_events,
            max_fuel: v.max_fuel,
            max_memory_bytes: v.max_memory_bytes,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOrbitPluginMcpOp {
    pub name: String,
    pub description: String,
}

impl From<OrbitPluginMcpOp> for FfiOrbitPluginMcpOp {
    fn from(v: OrbitPluginMcpOp) -> Self {
        Self {
            name: v.name,
            description: v.description,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiOrbitPluginUiSlot {
    SidePanelTab,
    StageCard,
    SettingsPanel,
}

impl From<OrbitPluginUiSlot> for FfiOrbitPluginUiSlot {
    fn from(v: OrbitPluginUiSlot) -> Self {
        match v {
            OrbitPluginUiSlot::SidePanelTab => Self::SidePanelTab,
            OrbitPluginUiSlot::StageCard => Self::StageCard,
            OrbitPluginUiSlot::SettingsPanel => Self::SettingsPanel,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOrbitPluginUiSlotDecl {
    pub slot: FfiOrbitPluginUiSlot,
    pub title: String,
}

impl From<OrbitPluginUiSlotDecl> for FfiOrbitPluginUiSlotDecl {
    fn from(v: OrbitPluginUiSlotDecl) -> Self {
        Self {
            slot: v.slot.into(),
            title: v.title,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOrbitPluginManifest {
    pub id: String,
    pub name: String,
    pub version: String,
    pub description: String,
    pub author: Option<String>,
    pub wasm_entry: String,
    pub capabilities: FfiOrbitPluginCapabilities,
    pub mcp_ops: Vec<FfiOrbitPluginMcpOp>,
    pub ui_slots: Vec<FfiOrbitPluginUiSlotDecl>,
}

impl From<OrbitPluginManifest> for FfiOrbitPluginManifest {
    fn from(v: OrbitPluginManifest) -> Self {
        Self {
            id: v.id,
            name: v.name,
            version: v.version,
            description: v.description,
            author: v.author,
            wasm_entry: v.wasm_entry,
            capabilities: v.capabilities.into(),
            mcp_ops: v.mcp_ops.into_iter().map(Into::into).collect(),
            ui_slots: v.ui_slots.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiInstalledPlugin {
    pub manifest: FfiOrbitPluginManifest,
    pub enabled: bool,
}

impl From<InstalledPluginView> for FfiInstalledPlugin {
    fn from(v: InstalledPluginView) -> Self {
        Self {
            manifest: v.manifest.into(),
            enabled: v.enabled,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMemoryStatus {
    Hypothesis,
    Confirmed,
    NeedsRevalidation,
}

impl From<MemoryStatus> for FfiMemoryStatus {
    fn from(v: MemoryStatus) -> Self {
        match v {
            MemoryStatus::Hypothesis => Self::Hypothesis,
            MemoryStatus::Confirmed => Self::Confirmed,
            MemoryStatus::NeedsRevalidation => Self::NeedsRevalidation,
        }
    }
}

impl From<FfiMemoryStatus> for MemoryStatus {
    fn from(v: FfiMemoryStatus) -> Self {
        match v {
            FfiMemoryStatus::Hypothesis => Self::Hypothesis,
            FfiMemoryStatus::Confirmed => Self::Confirmed,
            FfiMemoryStatus::NeedsRevalidation => Self::NeedsRevalidation,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMemoryCategory {
    Architecture,
    Convention,
    Debugging,
    Workflow,
    Decision,
    Preference,
}

impl From<MemoryCategory> for FfiMemoryCategory {
    fn from(v: MemoryCategory) -> Self {
        match v {
            MemoryCategory::Architecture => Self::Architecture,
            MemoryCategory::Convention => Self::Convention,
            MemoryCategory::Debugging => Self::Debugging,
            MemoryCategory::Workflow => Self::Workflow,
            MemoryCategory::Decision => Self::Decision,
            MemoryCategory::Preference => Self::Preference,
        }
    }
}

impl From<FfiMemoryCategory> for MemoryCategory {
    fn from(v: FfiMemoryCategory) -> Self {
        match v {
            FfiMemoryCategory::Architecture => Self::Architecture,
            FfiMemoryCategory::Convention => Self::Convention,
            FfiMemoryCategory::Debugging => Self::Debugging,
            FfiMemoryCategory::Workflow => Self::Workflow,
            FfiMemoryCategory::Decision => Self::Decision,
            FfiMemoryCategory::Preference => Self::Preference,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiProjectMemoryItem {
    pub id: String,
    pub workspace_root: String,
    pub title: String,
    pub content: String,
    pub category: FfiMemoryCategory,
    pub status: FfiMemoryStatus,
    pub confidence: f32,
    pub file_paths: Vec<String>,
    pub tags: Vec<String>,
    pub source_provider: Option<String>,
    pub source_agent_id: Option<String>,
    pub source_path: Option<String>,
    pub access_count: u64,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub last_accessed_ms: i64,
}

impl From<ProjectMemoryItem> for FfiProjectMemoryItem {
    fn from(v: ProjectMemoryItem) -> Self {
        Self {
            id: v.id,
            workspace_root: v.workspace_root,
            title: v.title,
            content: v.content,
            category: v.category.into(),
            status: v.status.into(),
            confidence: v.confidence,
            file_paths: v.file_paths,
            tags: v.tags,
            source_provider: v.source_provider,
            source_agent_id: v.source_agent_id,
            source_path: v.source_path,
            access_count: v.access_count,
            created_at_ms: v.created_at_ms,
            updated_at_ms: v.updated_at_ms,
            last_accessed_ms: v.last_accessed_ms,
        }
    }
}

// ---------------------------------------------------------------------------
// Group 5: Generalized Agent Update DTO
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiUpdateAgentRequest {
    pub host_id: String,
    pub agent_id: String,
    #[uniffi(default = None)]
    pub title: Option<String>,
    #[uniffi(default = None)]
    pub model: Option<String>,
    #[uniffi(default = None)]
    pub effort: Option<FfiReasoningEffort>,
    #[uniffi(default = None)]
    pub fast_mode: Option<bool>,
    #[uniffi(default = None)]
    pub mode: Option<FfiSessionMode>,
    #[uniffi(default = None)]
    pub labels: Option<HashMap<String, String>>,
    #[uniffi(default = None)]
    pub handle: Option<String>,
}

// ---------------------------------------------------------------------------
// Exported UniFFI Methods on `OrbitMobileCore` (38 Parity + 2 Helpers)
// ---------------------------------------------------------------------------

#[uniffi::export]
impl OrbitMobileCore {
    // --- Group 1: Stage & Composer (9 + 1 helper) ---

    pub fn agent_stage_prepend_delta(
        &self,
        req: FfiAgentStagePrependRequest,
    ) -> FfiAgentStagePrependDelta {
        let core_req: AgentStagePrependRequest = req.into();
        self.inner.agent_stage_prepend_delta(&core_req).into()
    }

    pub fn agent_stage_turns_slice(
        &self,
        host_id: String,
        agent_id: String,
        start_turn_index: u32,
        count: u32,
    ) -> Vec<FfiStageTurn> {
        let start = usize::try_from(start_turn_index).unwrap_or(usize::MAX);
        let limit = usize::try_from(count).unwrap_or(usize::MAX);
        self.inner
            .agent_stage_turns_slice(&host_id, &agent_id, start, limit)
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn get_context_occupancy(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<FfiContextOccupancyBreakdown, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let agent_id = normalize_required_id(&agent_id, "agent_id")?;
        self.inner
            .run_mobile_rpc(
                self.inner
                    .get_context_occupancy_on_host(&host_id, &agent_id),
            )
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn compact_agent_context(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let agent_id = normalize_required_id(&agent_id, "agent_id")?;
        self.inner
            .run_mobile_rpc(self.inner.compact_agent_context(&host_id, &agent_id))
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn send_prompt_with_behavior(
        &self,
        req: FfiSendPromptWithBehaviorRequest,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&req.host_id, "host_id")?;
        let agent_id = normalize_required_id(&req.agent_id, "agent_id")?;
        let badges = req.badges.into_iter().map(Into::into).collect();
        self.inner
            .run_mobile_rpc(self.inner.send_prompt_with_behavior_and_id_async(
                &host_id,
                &agent_id,
                &req.prompt,
                req.display_prompt,
                badges,
                req.behavior.into(),
                req.message_id,
            ))
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn preview_rewind_agent(
        &self,
        host_id: String,
        agent_id: String,
        to_seq: u64,
    ) -> Result<FfiRewindPreview, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let agent_id = normalize_required_id(&agent_id, "agent_id")?;
        self.inner
            .run_mobile_rpc(
                self.inner
                    .preview_rewind_agent_on_host(&host_id, &agent_id, to_seq),
            )
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn get_composer_draft(&self, draft_key: String) -> Result<Option<String>, FfiOrbitError> {
        let draft_key = normalize_required_id(&draft_key, "draft_key")?;
        self.inner
            .get_composer_draft(&draft_key)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn set_composer_draft(
        &self,
        draft_key: String,
        draft_json: String,
    ) -> Result<(), FfiOrbitError> {
        let draft_key = normalize_required_id(&draft_key, "draft_key")?;
        self.inner
            .set_composer_draft(&draft_key, &draft_json)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn delete_composer_draft(&self, draft_key: String) -> Result<(), FfiOrbitError> {
        let draft_key = normalize_required_id(&draft_key, "draft_key")?;
        self.inner
            .delete_composer_draft(&draft_key)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn mark_agent_read(&self, host_id: String, agent_id: String) {
        self.inner.mark_agent_read(&host_id, &agent_id);
    }

    // --- Group 2: Personal Agent & Workspace v2 / Scripts (9) ---

    pub fn personal_agent_briefing(
        &self,
        primary_router_host_id: Option<String>,
    ) -> FfiPersonalAgentBriefing {
        self.inner
            .personal_agent_briefing(primary_router_host_id)
            .into()
    }

    pub fn list_personal_agent_activity(
        &self,
        host_id: String,
        limit: u32,
        since_ms: Option<i64>,
    ) -> Result<Vec<FfiPersonalAgentActivityEntry>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let clamped_limit = limit.clamp(1, 500);
        self.inner
            .run_mobile_rpc(self.inner.list_personal_agent_activity(
                &host_id,
                clamped_limit,
                since_ms,
            ))
            .map(|items| items.into_iter().map(Into::into).collect())
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn create_workspace_v2(
        &self,
        req: FfiCreateWorkspaceV2Request,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&req.host_id, "host_id")?;
        let source_cwd = validate_required_path(&req.source_cwd, "source_cwd")?;
        let title = normalize_optional_trimmed(req.title);
        let worktree_branch = normalize_optional_trimmed(req.worktree_branch);
        let base_ref = normalize_optional_trimmed(req.base_ref);
        self.inner.create_workspace_v2(
            &host_id,
            &source_cwd,
            title,
            req.isolation.into(),
            req.worktree_mode.into(),
            worktree_branch,
            base_ref,
            req.pr_number,
        );
        Ok(())
    }

    pub fn archive_workspace_v2(
        &self,
        host_id: String,
        workspace_id: String,
        keep_agents_unclassified: bool,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let workspace_id = normalize_required_id(&workspace_id, "workspace_id")?;
        self.inner
            .run_mobile_rpc(self.inner.archive_workspace_confirmed(
                &host_id,
                &workspace_id,
                keep_agents_unclassified,
            ))
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn unarchive_workspace(
        &self,
        host_id: String,
        workspace_id: String,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let workspace_id = normalize_required_id(&workspace_id, "workspace_id")?;
        self.inner
            .run_mobile_rpc(
                self.inner
                    .unarchive_workspace_confirmed(&host_id, &workspace_id),
            )
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn rename_workspace_confirmed(
        &self,
        host_id: String,
        workspace_id: String,
        title: String,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let workspace_id = normalize_required_id(&workspace_id, "workspace_id")?;
        let trimmed_title = normalize_required_id(&title, "title")?;
        self.inner
            .run_mobile_rpc(self.inner.rename_workspace_confirmed(
                &host_id,
                &workspace_id,
                &trimmed_title,
            ))
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn request_workspace_scripts(
        &self,
        host_id: String,
        workspace_id: String,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let workspace_id = normalize_required_id(&workspace_id, "workspace_id")?;
        self.inner.list_workspace_scripts(&host_id, &workspace_id);
        Ok(())
    }

    pub fn start_workspace_script(
        &self,
        host_id: String,
        workspace_id: String,
        script_name: String,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let workspace_id = normalize_required_id(&workspace_id, "workspace_id")?;
        let script_name = normalize_required_id(&script_name, "script_name")?;
        self.inner
            .start_workspace_script(&host_id, &workspace_id, &script_name);
        Ok(())
    }

    pub fn stop_workspace_script(
        &self,
        host_id: String,
        workspace_id: String,
        script_name: String,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let workspace_id = normalize_required_id(&workspace_id, "workspace_id")?;
        let script_name = normalize_required_id(&script_name, "script_name")?;
        self.inner
            .stop_workspace_script(&host_id, &workspace_id, &script_name);
        Ok(())
    }

    // --- Group 3: Tools (Files / Git / Terminal / Board / Automations) (7 + 1 helper) ---

    pub fn highlight_workspace_code(
        &self,
        req: FfiHighlightWorkspaceCodeRequest,
    ) -> FfiHighlightedCode {
        let requested = req
            .max_lines
            .map(|n| usize::try_from(n).unwrap_or(usize::MAX))
            .filter(|&n| n > 0)
            .unwrap_or(MAX_WORKSPACE_HIGHLIGHT_LINES);
        let capped = requested.min(MAX_WORKSPACE_HIGHLIGHT_LINES);
        highlight_workspace_code_capped_with_plain_lines(
            &req.language,
            &req.code,
            capped,
            &req.plain_line_numbers,
        )
        .into()
    }

    pub fn git_push(
        &self,
        host_id: String,
        cwd: String,
        remote: Option<String>,
        branch: Option<String>,
        set_upstream: bool,
    ) -> Result<GitPushResult, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let cwd = validate_required_path(&cwd, "cwd")?;
        let remote = normalize_optional_trimmed(remote);
        let branch = normalize_optional_trimmed(branch);
        self.inner
            .run_mobile_rpc(self.inner.git_push_on_host(
                &host_id,
                &cwd,
                remote,
                branch,
                set_upstream,
            ))
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn git_discard_files(
        &self,
        host_id: String,
        cwd: String,
        paths: Vec<String>,
        include_untracked: bool,
    ) -> Result<GitMutationOutcome, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let cwd = validate_required_path(&cwd, "cwd")?;
        if paths.is_empty() {
            return Err(FfiOrbitError::Core {
                detail: "git_discard_files requires at least one path".into(),
            });
        }
        if paths.len() > MAX_GIT_DISCARD_PATHS {
            return Err(FfiOrbitError::Core {
                detail: format!("git_discard_files accepts at most {MAX_GIT_DISCARD_PATHS} paths"),
            });
        }
        for path in &paths {
            validate_git_discard_path(path)?;
        }
        self.inner
            .run_mobile_rpc(self.inner.git_discard_files_on_host(
                &host_id,
                &cwd,
                paths,
                include_untracked,
            ))
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn git_review_for_mode(
        &self,
        host_id: String,
        cwd: String,
        path: Option<String>,
        staged: bool,
    ) -> FfiGitReview {
        self.inner
            .git_review_for_mode(&host_id, &cwd, path.as_deref(), staged)
            .into()
    }

    pub fn start_terminal_slot(
        &self,
        host_id: String,
        cwd: String,
        cols: u16,
        rows: u16,
        slot: u8,
    ) {
        self.inner.start_terminal_slot(
            &host_id,
            &cwd,
            clamp_terminal_cols(cols),
            clamp_terminal_rows(rows),
            clamp_terminal_slot(slot),
        );
    }

    pub fn terminal_screen_delta_slot(
        &self,
        host_id: String,
        slot: u8,
        since_revision: u64,
    ) -> Option<FfiTerminalScreenDelta> {
        self.inner
            .terminal_screen_delta_slot(&host_id, clamp_terminal_slot(slot), since_revision)
            .map(Into::into)
    }

    pub fn update_workspace_board_cas(
        &self,
        req: FfiUpdateWorkspaceBoardCasRequest,
    ) -> Result<FfiWorkspaceBoardUpdateOutcome, FfiOrbitError> {
        let host_id = normalize_required_id(&req.host_id, "host_id")?;
        let workspace_id = normalize_required_id(&req.workspace_id, "workspace_id")?;
        let section = normalize_optional_trimmed(req.section);
        let updated_by = normalize_optional_trimmed(req.updated_by);
        self.inner
            .run_mobile_rpc(self.inner.update_workspace_board_cas_on_host(
                &host_id,
                &workspace_id,
                req.content,
                section,
                req.expected_revision,
                updated_by,
            ))
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn update_schedule(&self, req: FfiUpdateScheduleRequest) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&req.host_id, "host_id")?;
        let schedule_id = normalize_required_id(&req.schedule_id, "schedule_id")?;
        let name = normalize_optional_trimmed(req.name);
        let cron_expr = normalize_optional_trimmed(req.cron_expr);
        let timezone = normalize_optional_trimmed(req.timezone);
        let prompt = normalize_optional_trimmed(req.prompt);
        self.inner.update_schedule(
            &host_id,
            &schedule_id,
            name,
            cron_expr,
            timezone,
            prompt,
            req.max_runs,
            req.archive_on_finish,
        );
        Ok(())
    }

    // --- Group 4: Settings Tier-2 (12) ---

    pub fn get_sandbox_config(
        &self,
        host_id: String,
    ) -> Result<Option<FfiSandboxPolicy>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        self.inner
            .run_mobile_rpc(self.inner.get_sandbox_config(&host_id))
            .map(|opt| opt.map(Into::into))
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn get_usage_insights(
        &self,
        host_id: String,
        days: u32,
    ) -> Result<FfiUsageInsightsSnapshot, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let clamped_days = days.clamp(1, 90);
        self.inner
            .run_mobile_rpc(
                self.inner
                    .get_usage_insights_on_host(&host_id, clamped_days),
            )
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn get_control_operation_status(
        &self,
        host_id: String,
        op_id: String,
    ) -> Result<FfiControlOperationStatus, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let op_id = normalize_required_id(&op_id, "op_id")?;
        self.inner
            .run_mobile_rpc(
                self.inner
                    .get_control_operation_status_on_host(&host_id, &op_id),
            )
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn list_managed_skills(
        &self,
        host_id: String,
        cwd: Option<String>,
    ) -> Result<Vec<FfiManagedSkillRecord>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let exact_cwd = normalize_optional_path(cwd, "cwd")?;
        self.inner
            .run_mobile_rpc(self.inner.list_managed_skills_async(&host_id, exact_cwd))
            .map(|items| items.into_iter().map(Into::into).collect())
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn list_external_mcp_servers(
        &self,
        host_id: String,
        cwd: Option<String>,
    ) -> Result<Vec<FfiExternalMcpServerRecord>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let exact_cwd = normalize_optional_path(cwd, "cwd")?;
        self.inner
            .run_mobile_rpc(
                self.inner
                    .list_external_mcp_servers_async(&host_id, exact_cwd),
            )
            .map(|items| items.into_iter().map(Into::into).collect())
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn toggle_external_mcp_server(
        &self,
        host_id: String,
        server_id: String,
        enabled: bool,
        cwd: Option<String>,
    ) -> Result<Vec<FfiExternalMcpServerRecord>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let server_id = normalize_required_id(&server_id, "server_id")?;
        let exact_cwd = normalize_optional_path(cwd, "cwd")?;
        self.inner
            .run_mobile_rpc(
                self.inner
                    .toggle_external_mcp_server_async(&host_id, &server_id, enabled, exact_cwd),
            )
            .map(|items| items.into_iter().map(Into::into).collect())
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn list_plugins(&self, host_id: String) -> Result<Vec<FfiInstalledPlugin>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        self.inner
            .run_mobile_rpc(self.inner.list_plugins(&host_id))
            .map(|items| items.into_iter().map(Into::into).collect())
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn set_plugin_enabled(
        &self,
        host_id: String,
        plugin_id: String,
        enabled: bool,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let plugin_id = normalize_required_id(&plugin_id, "plugin_id")?;
        self.inner
            .run_mobile_rpc(self.inner.set_plugin_enabled(&host_id, &plugin_id, enabled))
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn list_project_memories(
        &self,
        host_id: String,
        cwd: String,
        status: Option<FfiMemoryStatus>,
        category: Option<FfiMemoryCategory>,
        query: Option<String>,
        limit: Option<u32>,
    ) -> Result<Vec<FfiProjectMemoryItem>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let exact_cwd = validate_required_path(&cwd, "cwd")?;
        let clamped_limit = Some(limit.unwrap_or(200).clamp(1, 500));
        self.inner
            .run_mobile_rpc(self.inner.list_project_memories(
                &host_id,
                &exact_cwd,
                status.map(Into::into),
                category.map(Into::into),
                query,
                clamped_limit,
            ))
            .map(|items| items.into_iter().map(Into::into).collect())
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn confirm_project_memory(
        &self,
        host_id: String,
        cwd: String,
        memory_id: String,
    ) -> Result<FfiProjectMemoryItem, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let exact_cwd = validate_required_path(&cwd, "cwd")?;
        let memory_id = normalize_required_id(&memory_id, "memory_id")?;
        self.inner
            .run_mobile_rpc(
                self.inner
                    .confirm_project_memory(&host_id, &exact_cwd, &memory_id),
            )
            .map(Into::into)
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn delete_project_memory(
        &self,
        host_id: String,
        cwd: String,
        memory_id: String,
    ) -> Result<bool, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let exact_cwd = validate_required_path(&cwd, "cwd")?;
        let memory_id = normalize_required_id(&memory_id, "memory_id")?;
        self.inner
            .run_mobile_rpc(
                self.inner
                    .delete_project_memory(&host_id, &exact_cwd, &memory_id),
            )
            .map_err(|detail| FfiOrbitError::Core { detail })
    }

    pub fn export_host_pairing_uri(&self, host_id: String) -> Result<String, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        self.inner
            .export_host_pairing_uri(&host_id)
            .map_err(|e| FfiOrbitError::Core {
                detail: e.to_string(),
            })
    }

    // --- Group 5: Generalized Agent Update (1) ---

    pub fn update_agent(&self, req: FfiUpdateAgentRequest) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&req.host_id, "host_id")?;
        let agent_id = normalize_required_id(&req.agent_id, "agent_id")?;
        self.inner.update_agent_full(
            &host_id,
            &agent_id,
            req.title,
            req.model,
            req.effort.map(Into::into),
            req.fast_mode,
            req.mode.map(Into::into),
            req.labels,
            req.handle,
        );
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use super::*;

    #[test]
    fn git_discard_path_validation_rejects_unsafe_paths_and_accepts_relative_files() {
        assert!(validate_git_discard_path("src/main.rs").is_ok());
        assert!(validate_git_discard_path("file with trailing space ").is_ok());
        assert!(validate_git_discard_path("./src/lib.rs").is_ok());
        assert!(validate_git_discard_path("").is_err());
        assert!(validate_git_discard_path("-rf").is_err());
        assert!(validate_git_discard_path("./-rf").is_err());
        assert!(validate_git_discard_path("././--force").is_err());
        assert!(validate_git_discard_path(".").is_err());
        assert!(validate_git_discard_path("./").is_err());
        assert!(validate_git_discard_path("/etc/passwd").is_err());
        assert!(validate_git_discard_path("~/secret").is_err());
        assert!(validate_git_discard_path("../escape.rs").is_err());
        assert!(validate_git_discard_path(".git/config").is_err());
        assert!(validate_git_discard_path("sub/.GIT/HEAD").is_err());
        assert!(validate_git_discard_path("a\\b.rs").is_err());
        assert!(validate_git_discard_path("bad\0path").is_err());
    }

    #[test]
    fn path_id_and_draft_key_validation_reject_blank_and_nul_bytes() {
        assert_eq!(
            validate_required_path("  /tmp/dir with space ", "cwd")
                .ok()
                .as_deref(),
            Some("  /tmp/dir with space ")
        );
        assert!(validate_required_path("   ", "cwd").is_err());
        assert!(validate_required_path("/tmp/bad\0path", "cwd").is_err());

        assert!(matches!(normalize_optional_path(None, "cwd"), Ok(None)));
        assert!(matches!(
            normalize_optional_path(Some("   ".into()), "cwd"),
            Ok(None)
        ));
        assert_eq!(
            normalize_optional_path(Some("dir ".into()), "cwd")
                .ok()
                .flatten()
                .as_deref(),
            Some("dir ")
        );
        assert!(normalize_optional_path(Some("dir\0bad".into()), "cwd").is_err());

        assert_eq!(
            normalize_required_id("  host_1 ", "host_id")
                .ok()
                .as_deref(),
            Some("host_1")
        );
        assert!(normalize_required_id("  ", "host_id").is_err());
        assert!(normalize_required_id("host\0_1", "host_id").is_err());

        let Ok(core) = OrbitMobileCore::open_in_memory() else {
            panic!("failed to open in-memory OrbitMobileCore");
        };
        assert!(core.get_composer_draft("   ".into()).is_err());
        assert!(core.get_composer_draft("bad\0key".into()).is_err());
        assert!(core.set_composer_draft("".into(), "{}".into()).is_err());
        assert!(core.set_composer_draft("a\0b".into(), "{}".into()).is_err());
        assert!(core.delete_composer_draft(" ".into()).is_err());
        assert!(core.delete_composer_draft("a\0b".into()).is_err());

        let too_many_paths: Vec<String> = (0..=MAX_GIT_DISCARD_PATHS)
            .map(|idx| format!("src/file_{idx}.rs"))
            .collect();
        assert!(
            core.git_discard_files("host_1".into(), "/repo".into(), too_many_paths, false)
                .is_err()
        );
        assert!(core.export_host_pairing_uri("   ".into()).is_err());
        assert!(core.export_host_pairing_uri("missing_host".into()).is_err());
    }

    #[test]
    fn terminal_clamping_is_consistent_across_slot_and_dimensions() {
        assert_eq!(clamp_terminal_slot(0), 1);
        assert_eq!(clamp_terminal_slot(1), 1);
        assert_eq!(clamp_terminal_slot(250), 250);
        assert_eq!(clamp_terminal_slot(255), 250);

        assert_eq!(clamp_terminal_cols(0), 20);
        assert_eq!(clamp_terminal_cols(80), 80);
        assert_eq!(clamp_terminal_cols(u16::MAX), 500);

        assert_eq!(clamp_terminal_rows(0), 4);
        assert_eq!(clamp_terminal_rows(24), 24);
        assert_eq!(clamp_terminal_rows(u16::MAX), 200);
    }

    #[test]
    fn read_workspace_file_request_validates_inputs_and_is_reentrant_safe_on_tokio() {
        let Ok(core) = OrbitMobileCore::open_in_memory() else {
            panic!("failed to open in-memory OrbitMobileCore");
        };
        let invalid_req = super::super::FfiReadWorkspaceFileRequest {
            host_id: "   ".into(),
            cwd: "/repo".into(),
            path: "README.md".into(),
            offset_bytes: None,
            max_bytes: None,
            expected_etag: None,
        };
        assert!(core.read_workspace_file_request(invalid_req).is_err());

        let nul_path_req = super::super::FfiReadWorkspaceFileRequest {
            host_id: "host_1".into(),
            cwd: "/repo".into(),
            path: "bad\0file".into(),
            offset_bytes: None,
            max_bytes: None,
            expected_etag: None,
        };
        assert!(core.read_workspace_file_request(nul_path_req).is_err());

        // Calling from inside an active Tokio runtime MUST NOT panic ("Cannot start a runtime from within a runtime").
        let Ok(rt) = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        else {
            panic!("failed to create test Tokio runtime");
        };
        rt.block_on(async {
            let res = core.read_workspace_file_request(super::super::FfiReadWorkspaceFileRequest {
                host_id: "missing_host".into(),
                cwd: "/repo".into(),
                path: "README.md".into(),
                offset_bytes: None,
                max_bytes: None,
                expected_etag: None,
            });
            assert!(res.is_err());
        });
    }

    #[test]
    fn highlighted_token_and_agent_stage_preserve_parity_fields() {
        let tok = super::super::FfiHighlightedToken::from(
            orbit_client_core::render::HighlightedTokenView {
                text: "fn".into(),
                fg_hex: "#FF7B72".into(),
                light_fg_hex: "#CF222E".into(),
                bold: true,
                italic: false,
            },
        );
        assert_eq!(tok.light_fg_hex.as_deref(), Some("#CF222E"));

        let stage = super::super::FfiAgentStage::from(orbit_client_core::stage::AgentStageView {
            revision: 7,
            host_id: "host_1".into(),
            agent: None,
            turns: vec![],
            pending_permissions: vec![],
            pending_questions: vec![],
            pending_plan_approval: Some(orbit_client_core::stage::PendingPlanApprovalView {
                seq: 42,
                request_id: "req_1".into(),
                title: "Approve plan".into(),
                plan_markdown: "# Plan".into(),
                plan_title: Some("Plan".into()),
                plan_file_path: None,
                summary: None,
                allowed_prompts: vec![],
                source: None,
                blocks: vec![],
                timestamp_ms: None,
            }),
            session_turn_diffs: vec![],
            insights: orbit_client_core::stage::SessionInsightsView::default(),
            latest_seq: 42,
        });
        assert_eq!(
            stage
                .pending_plan_approval
                .as_ref()
                .map(|p| p.request_id.as_str()),
            Some("req_1")
        );
    }

    #[test]
    fn composer_draft_roundtrip_and_highlight_workspace_code_work_in_memory() {
        let Ok(core) = OrbitMobileCore::open_in_memory() else {
            panic!("failed to open in-memory OrbitMobileCore");
        };
        let key = "host_1::ag_1".to_string();
        assert!(matches!(core.get_composer_draft(key.clone()), Ok(None)));
        assert!(
            core.set_composer_draft(key.clone(), r#"{"text":"hello"}"#.into())
                .is_ok()
        );
        assert_eq!(
            core.get_composer_draft(key.clone())
                .ok()
                .flatten()
                .as_deref(),
            Some(r#"{"text":"hello"}"#)
        );
        assert!(core.delete_composer_draft(key.clone()).is_ok());
        assert!(matches!(core.get_composer_draft(key), Ok(None)));

        let highlighted = core.highlight_workspace_code(FfiHighlightWorkspaceCodeRequest {
            language: "rust".into(),
            code: "fn main() {\n    println!(\"hi\");\n}\n".into(),
            max_lines: Some(16),
            plain_line_numbers: vec![],
        });
        assert_eq!(highlighted.language, "rust");
        assert!(highlighted.total_lines >= 3);
        assert!(!highlighted.lines.is_empty());

        let briefing = core.personal_agent_briefing(None);
        assert_eq!(briefing.counts.needs_you, 0);
        assert!(briefing.personal_agent.is_none());

        let prepend = core.agent_stage_prepend_delta(FfiAgentStagePrependRequest {
            host_id: "host_1".into(),
            agent_id: "ag_missing".into(),
            since_revision: 0,
            since_aux_revision: None,
            known_first_turn_key: String::new(),
            known_second_turn_key: String::new(),
            known_tail_turn_key: String::new(),
            known_turn_count: 0,
            known_latest_seq: None,
            omit_session_diffs: true,
        });
        assert_eq!(prepend.host_id, "host_1");
        assert!(prepend.prepended_turns.is_empty());

        let slice = core.agent_stage_turns_slice("host_1".into(), "ag_missing".into(), 0, 8);
        assert!(slice.is_empty());
    }

    #[test]
    fn dto_conversions_preserve_fields_and_maps() {
        let mut masked_env = BTreeMap::new();
        masked_env.insert("API_KEY".to_string(), "****1234".to_string());
        let mcp = FfiExternalMcpServerRecord::from(ExternalMcpServerRecord {
            id: "orbit_user:fs".into(),
            name: "filesystem".into(),
            scope: McpServerScope::OrbitUser,
            transport: McpTransportKind::Stdio {
                command: "npx".into(),
                args: vec!["-y".into(), "@mcp/fs".into()],
            },
            env_keys: vec!["API_KEY".into()],
            masked_env,
            masked_headers: BTreeMap::new(),
            enabled: true,
            editable: true,
            source_path: "/tmp/mcp.json".into(),
            last_probe: None,
        });
        assert_eq!(mcp.scope, FfiMcpServerScope::OrbitUser);
        assert_eq!(
            mcp.masked_env.get("API_KEY").map(String::as_str),
            Some("****1234")
        );

        let sandbox = FfiSandboxPolicy::from(SandboxPolicy {
            mode: SandboxMode::WorkspaceWrite,
            writable_roots: vec!["/workspace".into()],
            denied_read_paths: vec!["~/.ssh".into()],
            allow_network: false,
            allowed_domains: vec![],
            denied_domains: vec!["evil.example".into()],
        });
        assert_eq!(sandbox.mode, FfiSandboxMode::WorkspaceWrite);
        assert!(!sandbox.allow_network);

        let occupancy = FfiContextOccupancyBreakdown::from(ContextOccupancyBreakdown {
            agent_id: "ag_1".into(),
            model: "claude-sonnet-4".into(),
            context_window_tokens: 200_000,
            total_used_tokens: 50_000,
            occupancy_percent: 25.0,
            segments: vec![ContextSegment {
                category: "history".into(),
                label: "History".into(),
                tokens: 50_000,
                percent: 25.0,
            }],
        });
        assert_eq!(occupancy.segments.len(), 1);
        assert_eq!(occupancy.total_used_tokens, 50_000);
    }
}
