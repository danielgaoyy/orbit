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
    ActiveTurnBehavior, ControlOperationItemView, ControlOperationStatusView,
    ExternalMcpServerRecord, GitMutationOutcome, GitPushResult, InstalledPluginView,
    ManagedSkillRecord, McpProbeResult, McpServerScope, McpToolSummary, McpTransportKind,
    MemoryCategory, MemoryStatus, OrbitPluginCapabilities, OrbitPluginManifest, OrbitPluginMcpOp,
    OrbitPluginUiSlot, OrbitPluginUiSlotDecl, PersonalAgentActivityEntry, ProjectMemoryItem,
    RewindCheckpointKind, RouterRecommendation, SandboxMode, SandboxPolicy, SkillSource,
    WorkspaceIsolation, WorktreeCreateMode,
};

use super::{
    FfiAgentCard, FfiDiffFile, FfiGitReview, FfiHighlightedLine, FfiOrbitError,
    FfiPendingPlanApproval, FfiPromptBadge, FfiProviderKind, FfiReasoningEffort,
    FfiSessionInsights, FfiSessionMode, FfiStageTurn, FfiTerminalRow, FfiTimelineItem,
    FfiWorkspaceBoardSnapshot, FfiWorkspaceScriptInfo, OrbitMobileCore, ffi_err, ffi_vec,
    opt_trimmed,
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
        return Err(ffi_err(format!("{field} cannot contain NUL bytes")));
    }
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err(ffi_err(format!("{field} cannot be empty")));
    }
    Ok(trimmed.to_string())
}

/// Validates a required filesystem path argument while preserving meaningful
/// leading/trailing spaces and rejecting NUL bytes.
pub(crate) fn validate_required_path(value: &str, field: &str) -> Result<String, FfiOrbitError> {
    if value.contains('\0') {
        return Err(ffi_err(format!("{field} cannot contain NUL bytes")));
    }
    if value.trim().is_empty() {
        return Err(ffi_err(format!("{field} cannot be empty")));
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
        Some(raw) if raw.contains('\0') => {
            Err(ffi_err(format!("{field} cannot contain NUL bytes")))
        }
        Some(raw) if raw.trim().is_empty() => Ok(None),
        Some(raw) => Ok(Some(raw)),
    }
}

fn validate_git_discard_path(raw_path: &str) -> Result<(), FfiOrbitError> {
    core_validate_git_discard_path(raw_path).map_err(ffi_err)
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

ffi_from_struct!(FfiAgentStagePrependRequest => AgentStagePrependRequest {
    host_id, agent_id, since_revision, since_aux_revision, known_first_turn_key,
    known_second_turn_key, known_tail_turn_key, known_turn_count, known_latest_seq,
    omit_session_diffs,
});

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

ffi_from_struct!(AgentStagePrependDeltaView => FfiAgentStagePrependDelta {
    revision, host_id, opt agent, fallback_full, replace_head_count, vec prepended_turns,
    tail_replace_from_turn_index, vec tail_changed_turns, total_turn_count,
    window_start_turn_index, has_older_turns, has_older_history, oldest_loaded_seq, latest_seq,
    aux_revision, aux_unchanged, vec pending_permissions, vec pending_questions,
    opt pending_plan_approval, vec session_turn_diffs, insights, active_turn_key,
});

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiActiveTurnBehavior {
    Steer,
    Queue,
    Interrupt,
}

ffi_from_enum!(FfiActiveTurnBehavior => ActiveTurnBehavior { Steer, Queue, Interrupt });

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
    #[uniffi(default = None)]
    pub command_invocation: Option<crate::FfiSlashCommandInvocation>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiRewindCheckpointKind {
    GitTree,
    RecordedDiffs,
    None,
}

ffi_from_enum!(RewindCheckpointKind => FfiRewindCheckpointKind { GitTree, RecordedDiffs, None });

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

ffi_from_struct!(RewindPreviewFileView => FfiRewindPreviewFile {
    path, action, additions, deletions, reverse_unified_diff, has_external_conflict, opt diff_file,
});

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRewindPreview {
    pub agent_id: String,
    pub to_seq: u64,
    pub checkpoint_kind: FfiRewindCheckpointKind,
    pub files: Vec<FfiRewindPreviewFile>,
    pub external_conflicts: Vec<String>,
}

ffi_from_struct!(RewindPreviewView => FfiRewindPreview {
    agent_id, to_seq, checkpoint_kind, vec files, external_conflicts,
});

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

ffi_from_struct!(BriefingAgentRef => FfiBriefingAgentRef {
    host_id, host_name, agent_id, title, provider, status_label, is_busy, is_awaiting,
});

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBriefingDecisionKind {
    Plan,
    Permission,
    Awaiting,
    Error,
}

ffi_from_enum!(BriefingDecisionKind => FfiBriefingDecisionKind { Plan, Permission, Awaiting, Error });

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiRouterRecommendation {
    pub decision: String,
    pub reason: String,
    pub created_at_rfc3339: String,
}

ffi_from_struct!(RouterRecommendation => FfiRouterRecommendation |v| {
    decision, reason, created_at_rfc3339: v.created_at.to_rfc3339(),
});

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

ffi_from_struct!(BriefingDecision => FfiBriefingDecision {
    key, kind, host_id, host_name, agent_id, agent_title, request_id, summary, risk_level,
    human_only, batch_eligible, opt router_recommendation, dispatched_by_personal_agent,
    updated_at_ms,
});

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBriefingWorkerState {
    Running,
    Awaiting,
    Error,
    Done,
    Idle,
}

ffi_from_enum!(BriefingWorkerState => FfiBriefingWorkerState { Running, Awaiting, Error, Done, Idle });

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

ffi_from_struct!(BriefingWorker => FfiBriefingWorker {
    host_id, host_name, agent_id, title, provider, state, step_preview, worktree_branch,
    updated_at_ms,
});

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBriefingMissionState {
    Running,
    Awaiting,
    Error,
    Done,
}

ffi_from_enum!(BriefingMissionState => FfiBriefingMissionState { Running, Awaiting, Error, Done });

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

ffi_from_struct!(BriefingMission => FfiBriefingMission {
    key, root, vec workers, host_names, done, total, state, updated_at_ms,
});

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBriefingWaitKind {
    Timer,
    Goal,
    Background,
}

ffi_from_enum!(BriefingWaitKind => FfiBriefingWaitKind { Timer, Goal, Background });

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

ffi_from_struct!(BriefingWaitItem => FfiBriefingWaitItem {
    key, kind, host_id, agent_id, title, detail, due_at_ms,
});

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingHost {
    pub host_id: String,
    pub name: String,
    pub online: bool,
    pub is_personal_agent_host: bool,
}

ffi_from_struct!(BriefingHost => FfiBriefingHost {
    host_id, name, online, is_personal_agent_host,
});

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingCounts {
    pub needs_you: u32,
    pub running: u32,
    pub done_recent: u32,
    pub hosts_online: u32,
    pub hosts_total: u32,
}

ffi_from_struct!(BriefingCounts => FfiBriefingCounts {
    needs_you, running, done_recent, hosts_online, hosts_total,
});

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBriefingSinceLastVisit {
    pub completed: u32,
    pub auto_handled: u32,
}

ffi_from_struct!(BriefingSinceLastVisit => FfiBriefingSinceLastVisit { completed, auto_handled });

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

ffi_from_struct!(BriefingGoalSnapshot => FfiBriefingGoalSnapshot {
    host_id, host_name, agent_id, goal_id, status, objective, updated_at_ms,
});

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

ffi_from_struct!(PersonalAgentBriefingView => FfiPersonalAgentBriefing {
    opt personal_agent, vec needs_you, vec missions, vec other_active, vec waiting, vec hosts,
    counts, since_last_visit, vec goal_snapshots,
});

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

ffi_from_struct!(PersonalAgentActivityEntry => FfiPersonalAgentActivityEntry {
    seq, timestamp_ms, actor, decision, host_id, agent_id, agent_title, summary, risk_level,
    reason, request_id,
});

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorkspaceIsolation {
    Local,
    Worktree,
}

ffi_from_enum!(FfiWorkspaceIsolation => WorkspaceIsolation { Local, Worktree });

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorktreeCreateMode {
    BranchOff,
    CheckoutBranch,
    CheckoutPr,
}

ffi_from_enum!(FfiWorktreeCreateMode => WorktreeCreateMode {
    BranchOff, CheckoutBranch, CheckoutPr,
});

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

ffi_from_struct!(HighlightedCodeView => FfiHighlightedCode {
    language, vec lines, total_lines, total_lines_exact, truncated,
});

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

ffi_from_struct!(TerminalScreenDeltaView => FfiTerminalScreenDelta {
    revision, slot, reset, cols, rows, cursor_row, cursor_col, vec changed_rows, scrollback_lines,
});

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

ffi_from_struct!(WorkspaceBoardUpdateOutcome => FfiWorkspaceBoardUpdateOutcome {
    ok, conflict, board,
});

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

ffi_from_enum!(SandboxMode => FfiSandboxMode { Off, WorkspaceWrite, StrictReadOnly });

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSandboxPolicy {
    pub mode: FfiSandboxMode,
    pub writable_roots: Vec<String>,
    pub denied_read_paths: Vec<String>,
    pub allow_network: bool,
    pub allowed_domains: Vec<String>,
    pub denied_domains: Vec<String>,
}

ffi_from_struct!(SandboxPolicy => FfiSandboxPolicy {
    mode, writable_roots, denied_read_paths, allow_network, allowed_domains, denied_domains,
});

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

ffi_from_struct!(ControlOperationItemView => FfiControlOperationItem {
    item_index, method, field, target_value, rpc_id, rpc_id_num, status, error,
    resolved_at_shim_seq,
});

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiControlOperationStatus {
    pub found: bool,
    pub op_id: String,
    pub agent_id: Option<String>,
    pub aggregate_status: String,
    pub error: Option<String>,
    pub items: Vec<FfiControlOperationItem>,
}

ffi_from_struct!(ControlOperationStatusView => FfiControlOperationStatus {
    found, op_id, agent_id, aggregate_status, error, vec items,
});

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

ffi_bi_enum!(SkillSource <=> FfiSkillSource {
    OrbitUser, OrbitProject, ClaudeUser, ClaudeProject, CodexUser, AntigravityUser, Builtin,
});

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

ffi_bi_struct!(ManagedSkillRecord <=> FfiManagedSkillRecord {
    id, slug, name, description, source, path, enabled, editable, triggers, allowed_tools,
    has_scripts, has_references, approx_tokens, updated_at_ms, argument_hint, is_command,
});

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMcpServerScope {
    OrbitUser,
    ProjectDotMcp,
    ClaudeUser,
    CodexUser,
    AntigravityUser,
}

ffi_from_enum!(McpServerScope => FfiMcpServerScope {
    OrbitUser, ProjectDotMcp, ClaudeUser, CodexUser, AntigravityUser,
});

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

ffi_from_data_enum!(McpTransportKind => FfiMcpTransportKind {
    Stdio { command, args },
    StreamableHttp { url, header_keys },
});

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiMcpToolSummary {
    pub name: String,
    pub description: String,
}

ffi_from_struct!(McpToolSummary => FfiMcpToolSummary { name, description });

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

ffi_from_struct!(McpProbeResult => FfiMcpProbeResult {
    ok, server_name, server_version, protocol_version, vec tools, latency_ms, error, probed_at_ms,
});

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

ffi_from_struct!(ExternalMcpServerRecord => FfiExternalMcpServerRecord {
    id, name, scope, transport, env_keys, col masked_env, col masked_headers, enabled, editable,
    source_path, opt last_probe,
});

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOrbitPluginCapabilities {
    pub fs_read_globs: Vec<String>,
    pub http_domains: Vec<String>,
    pub hook_events: Vec<String>,
    pub max_fuel: Option<u64>,
    pub max_memory_bytes: Option<u32>,
}

ffi_from_struct!(OrbitPluginCapabilities => FfiOrbitPluginCapabilities {
    fs_read_globs, http_domains, hook_events, max_fuel, max_memory_bytes,
});

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOrbitPluginMcpOp {
    pub name: String,
    pub description: String,
}

ffi_from_struct!(OrbitPluginMcpOp => FfiOrbitPluginMcpOp { name, description });

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiOrbitPluginUiSlot {
    SidePanelTab,
    StageCard,
    SettingsPanel,
}

ffi_from_enum!(OrbitPluginUiSlot => FfiOrbitPluginUiSlot {
    SidePanelTab, StageCard, SettingsPanel,
});

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOrbitPluginUiSlotDecl {
    pub slot: FfiOrbitPluginUiSlot,
    pub title: String,
}

ffi_from_struct!(OrbitPluginUiSlotDecl => FfiOrbitPluginUiSlotDecl { slot, title });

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

ffi_from_struct!(OrbitPluginManifest => FfiOrbitPluginManifest {
    id, name, version, description, author, wasm_entry, capabilities, vec mcp_ops, vec ui_slots,
});

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiInstalledPlugin {
    pub manifest: FfiOrbitPluginManifest,
    pub enabled: bool,
}

ffi_from_struct!(InstalledPluginView => FfiInstalledPlugin { manifest, enabled });

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMemoryStatus {
    Hypothesis,
    Confirmed,
    NeedsRevalidation,
}

ffi_bi_enum!(MemoryStatus <=> FfiMemoryStatus { Hypothesis, Confirmed, NeedsRevalidation });

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMemoryCategory {
    Architecture,
    Convention,
    Debugging,
    Workflow,
    Decision,
    Preference,
}

ffi_bi_enum!(MemoryCategory <=> FfiMemoryCategory {
    Architecture, Convention, Debugging, Workflow, Decision, Preference,
});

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

ffi_from_struct!(ProjectMemoryItem => FfiProjectMemoryItem {
    id, workspace_root, title, content, category, status, confidence, file_paths, tags,
    source_provider, source_agent_id, source_path, access_count, created_at_ms, updated_at_ms,
    last_accessed_ms,
});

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
        self.inner
            .agent_stage_prepend_delta_for_mobile(&core_req)
            .into()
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
        ffi_vec(
            self.inner
                .agent_stage_turns_slice_for_mobile(&host_id, &agent_id, start, limit),
        )
    }

    pub fn compact_agent_context(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let agent_id = normalize_required_id(&agent_id, "agent_id")?;
        self.rpc(self.inner.compact_agent_context(&host_id, &agent_id))
    }

    pub fn compact_agent_context_with_options(
        &self,
        host_id: String,
        agent_id: String,
        focus: Option<String>,
        follow_up_prompt: Option<String>,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let agent_id = normalize_required_id(&agent_id, "agent_id")?;
        self.rpc(self.inner.compact_agent_context_with_options(
            &host_id,
            &agent_id,
            focus,
            follow_up_prompt,
        ))
    }

    pub fn restart_agent_runtime(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let agent_id = normalize_required_id(&agent_id, "agent_id")?;
        self.rpc(self.inner.restart_agent_runtime(&host_id, &agent_id))
    }

    pub fn send_prompt_with_behavior(
        &self,
        req: FfiSendPromptWithBehaviorRequest,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&req.host_id, "host_id")?;
        let agent_id = normalize_required_id(&req.agent_id, "agent_id")?;
        self.rpc(
            self.inner
                .send_prompt_with_behavior_id_and_invocation_async(
                    &host_id,
                    &agent_id,
                    &req.prompt,
                    req.display_prompt,
                    ffi_vec(req.badges),
                    req.behavior.into(),
                    req.message_id,
                    req.command_invocation.map(Into::into),
                ),
        )
    }

    pub fn preview_rewind_agent(
        &self,
        host_id: String,
        agent_id: String,
        to_seq: u64,
    ) -> Result<FfiRewindPreview, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let agent_id = normalize_required_id(&agent_id, "agent_id")?;
        self.rpc(
            self.inner
                .preview_rewind_agent_on_host(&host_id, &agent_id, to_seq),
        )
    }

    pub fn get_composer_draft(&self, draft_key: String) -> Result<Option<String>, FfiOrbitError> {
        let draft_key = normalize_required_id(&draft_key, "draft_key")?;
        self.inner.get_composer_draft(&draft_key).map_err(ffi_err)
    }

    pub fn set_composer_draft(
        &self,
        draft_key: String,
        draft_json: String,
    ) -> Result<(), FfiOrbitError> {
        let draft_key = normalize_required_id(&draft_key, "draft_key")?;
        self.inner
            .set_composer_draft(&draft_key, &draft_json)
            .map_err(ffi_err)
    }

    pub fn delete_composer_draft(&self, draft_key: String) -> Result<(), FfiOrbitError> {
        let draft_key = normalize_required_id(&draft_key, "draft_key")?;
        self.inner
            .delete_composer_draft(&draft_key)
            .map_err(ffi_err)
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
        self.rpc_vec(self.inner.list_personal_agent_activity(
            &host_id,
            limit.clamp(1, 500),
            since_ms,
        ))
    }

    pub fn create_workspace_v2(
        &self,
        req: FfiCreateWorkspaceV2Request,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&req.host_id, "host_id")?;
        let source_cwd = validate_required_path(&req.source_cwd, "source_cwd")?;
        self.inner.create_workspace_v2(
            &host_id,
            &source_cwd,
            opt_trimmed(req.title),
            req.isolation.into(),
            req.worktree_mode.into(),
            opt_trimmed(req.worktree_branch),
            opt_trimmed(req.base_ref),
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
        self.rpc(self.inner.archive_workspace_confirmed(
            &host_id,
            &workspace_id,
            keep_agents_unclassified,
        ))
    }

    pub fn unarchive_workspace(
        &self,
        host_id: String,
        workspace_id: String,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let workspace_id = normalize_required_id(&workspace_id, "workspace_id")?;
        self.rpc(
            self.inner
                .unarchive_workspace_confirmed(&host_id, &workspace_id),
        )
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
        self.rpc(
            self.inner
                .rename_workspace_confirmed(&host_id, &workspace_id, &trimmed_title),
        )
    }

    pub fn request_workspace_scripts(
        &self,
        host_id: String,
        workspace_id: String,
    ) -> Result<(), FfiOrbitError> {
        self.fetch_workspace_scripts_confirmed(host_id, workspace_id)
            .map(|_| ())
    }

    pub fn fetch_workspace_scripts_confirmed(
        &self,
        host_id: String,
        workspace_id: String,
    ) -> Result<Vec<FfiWorkspaceScriptInfo>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let workspace_id = normalize_required_id(&workspace_id, "workspace_id")?;
        self.rpc_vec(
            self.inner
                .list_workspace_scripts_confirmed(&host_id, &workspace_id),
        )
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
        self.rpc(
            self.inner
                .start_workspace_script_confirmed(&host_id, &workspace_id, &script_name),
        )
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
        self.rpc(
            self.inner
                .stop_workspace_script_confirmed(&host_id, &workspace_id, &script_name),
        )
    }

    // --- Group 3: Tools (Files / Git / Terminal / Board / Automations) (7 + 1 helper) ---

    pub fn highlight_workspace_code(
        &self,
        req: FfiHighlightWorkspaceCodeRequest,
    ) -> FfiHighlightedCode {
        let capped = req
            .max_lines
            .map(|n| usize::try_from(n).unwrap_or(usize::MAX))
            .filter(|&n| n > 0)
            .unwrap_or(MAX_WORKSPACE_HIGHLIGHT_LINES)
            .min(MAX_WORKSPACE_HIGHLIGHT_LINES);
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
        self.rpc(self.inner.git_push_on_host(
            &host_id,
            &cwd,
            opt_trimmed(remote),
            opt_trimmed(branch),
            set_upstream,
        ))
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
            return Err(ffi_err("git_discard_files requires at least one path"));
        }
        if paths.len() > MAX_GIT_DISCARD_PATHS {
            return Err(ffi_err(format!(
                "git_discard_files accepts at most {MAX_GIT_DISCARD_PATHS} paths"
            )));
        }
        for path in &paths {
            validate_git_discard_path(path)?;
        }
        self.rpc(
            self.inner
                .git_discard_files_on_host(&host_id, &cwd, paths, include_untracked),
        )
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
        self.rpc(self.inner.update_workspace_board_cas_on_host(
            &host_id,
            &workspace_id,
            req.content,
            opt_trimmed(req.section),
            req.expected_revision,
            opt_trimmed(req.updated_by),
        ))
    }

    pub fn update_schedule(&self, req: FfiUpdateScheduleRequest) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&req.host_id, "host_id")?;
        let schedule_id = normalize_required_id(&req.schedule_id, "schedule_id")?;
        self.inner.update_schedule(
            &host_id,
            &schedule_id,
            opt_trimmed(req.name),
            opt_trimmed(req.cron_expr),
            opt_trimmed(req.timezone),
            opt_trimmed(req.prompt),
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
        self.rpc_opt(self.inner.get_sandbox_config(&host_id))
    }

    pub fn get_control_operation_status(
        &self,
        host_id: String,
        op_id: String,
    ) -> Result<FfiControlOperationStatus, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let op_id = normalize_required_id(&op_id, "op_id")?;
        self.rpc(
            self.inner
                .get_control_operation_status_on_host(&host_id, &op_id),
        )
    }

    pub fn list_managed_skills(
        &self,
        host_id: String,
        cwd: Option<String>,
    ) -> Result<Vec<FfiManagedSkillRecord>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let exact_cwd = normalize_optional_path(cwd, "cwd")?;
        self.rpc_vec(self.inner.list_managed_skills_async(&host_id, exact_cwd))
    }

    pub fn list_external_mcp_servers(
        &self,
        host_id: String,
        cwd: Option<String>,
    ) -> Result<Vec<FfiExternalMcpServerRecord>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let exact_cwd = normalize_optional_path(cwd, "cwd")?;
        self.rpc_vec(
            self.inner
                .list_external_mcp_servers_async(&host_id, exact_cwd),
        )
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
        self.rpc_vec(
            self.inner
                .toggle_external_mcp_server_async(&host_id, &server_id, enabled, exact_cwd),
        )
    }

    pub fn list_plugins(&self, host_id: String) -> Result<Vec<FfiInstalledPlugin>, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        self.rpc_vec(self.inner.list_plugins(&host_id))
    }

    pub fn set_plugin_enabled(
        &self,
        host_id: String,
        plugin_id: String,
        enabled: bool,
    ) -> Result<(), FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        let plugin_id = normalize_required_id(&plugin_id, "plugin_id")?;
        self.rpc(self.inner.set_plugin_enabled(&host_id, &plugin_id, enabled))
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
        self.rpc_vec(self.inner.list_project_memories(
            &host_id,
            &exact_cwd,
            status.map(Into::into),
            category.map(Into::into),
            query,
            clamped_limit,
        ))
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
        self.rpc(
            self.inner
                .confirm_project_memory(&host_id, &exact_cwd, &memory_id),
        )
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
        self.rpc(
            self.inner
                .delete_project_memory(&host_id, &exact_cwd, &memory_id),
        )
    }

    pub fn export_host_pairing_uri(&self, host_id: String) -> Result<String, FfiOrbitError> {
        let host_id = normalize_required_id(&host_id, "host_id")?;
        self.inner
            .export_host_pairing_uri(&host_id)
            .map_err(ffi_err)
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

        let occupancy =
            crate::FfiContextOccupancyBreakdown::from(orbit_protocol::ContextOccupancyBreakdown {
                agent_id: "ag_1".into(),
                model: "claude-sonnet-4".into(),
                context_window_tokens: 200_000,
                total_used_tokens: 50_000,
                occupancy_percent: 25.0,
                level: orbit_protocol::ContextOccupancyLevel::Normal,
                segments: vec![orbit_protocol::ContextSegment {
                    category: "history".into(),
                    label: "History".into(),
                    tokens: 50_000,
                    percent: 25.0,
                }],
                top_consumers: Vec::new(),
            });
        assert_eq!(occupancy.segments.len(), 1);
        assert_eq!(occupancy.total_used_tokens, 50_000);
    }
}
