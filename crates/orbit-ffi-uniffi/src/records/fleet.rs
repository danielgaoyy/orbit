#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiClientProject {
    pub project_id: String,
    pub host_id: String,
    pub name: String,
    pub directories: Vec<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiHostCard {
    pub host_id: String,
    pub display_name: String,
    pub hostname: String,
    pub custom_name: Option<String>,
    pub ssh_alias: Option<String>,
    pub route_mode: FfiHostRouteMode,
    pub remote_daemon_port: u16,
    pub custom_direct_endpoint: Option<String>,
    pub via_ssh_tunnel: bool,
    pub last_ping_ms: Option<u32>,
    pub daemon_version: Option<String>,
    pub daemon_protocol_version: Option<u32>,
    pub client_protocol_version: u32,
    pub os_arch: Option<String>,
    pub daemon_pubkey_b64: String,
    pub direct_endpoints: Vec<String>,
    pub relay_url: Option<String>,
    pub connection_state: FfiConnectionState,
    pub last_error: Option<String>,
    pub available_providers: Vec<FfiProviderKind>,
    pub workspace_count: u32,
    pub agent_count: u32,
    pub pending_approval_count: u32,
    pub supports_server_queue: bool,
    pub is_local: bool,
    pub mesh_participate: bool,
    #[uniffi(default = false)]
    pub supports_safe_queue_flush: bool,
    #[uniffi(default = false)]
    pub board_cas_supported: bool,
    #[uniffi(default = false)]
    pub composer_draft_sync_supported: bool,
    #[uniffi(default = false)]
    pub supports_rich_side_sessions: bool,
    #[uniffi(default = false)]
    pub supports_cli_install: bool,
    #[uniffi(default = false)]
    pub supports_command_kernel_v2: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiLocalBootstrapStatus {
    pub stage: String,
    pub error: Option<String>,
    pub opted_out: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFleetOverview {
    pub revision: u64,
    pub total_pending_approvals: u32,
    pub hosts: Vec<FfiHostCard>,
    pub projects: Vec<FfiClientProject>,
    pub project_order: Vec<String>,
    #[uniffi(default = None)]
    pub local_bootstrap: Option<FfiLocalBootstrapStatus>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiNestedGitRepo {
    pub path: String,
    pub relative_path: String,
    pub name: String,
    pub git_branch: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiGitReposInspection {
    pub path: String,
    pub is_git_repo: bool,
    pub git_branch: Option<String>,
    pub nested_git_repos: Vec<FfiNestedGitRepo>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDiscoveredProject {
    pub path: String,
    pub name: String,
    pub git_branch: Option<String>,
    pub is_git_repo: bool,
    pub last_modified_unix: i64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDirectoryEntry {
    pub name: String,
    pub path: String,
    pub is_git_repo: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDirectoryListing {
    pub current_path: String,
    pub parent_path: Option<String>,
    pub entries: Vec<FfiDirectoryEntry>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiThinkingOptionSpec {
    pub effort: FfiReasoningEffort,
    pub label: String,
    pub description: Option<String>,
    pub is_default: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiProviderModelSpec {
    pub id: String,
    pub label: String,
    pub description: String,
    pub is_default: bool,
    pub default_effort: Option<FfiReasoningEffort>,
    pub thinking_options: Vec<FfiThinkingOptionSpec>,
    pub supports_fast_mode: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiProviderModelCatalog {
    pub provider: FfiProviderKind,
    pub models: Vec<FfiProviderModelSpec>,
    pub configured_default_model: Option<String>,
    pub configured_default_effort: Option<FfiReasoningEffort>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTerminalSummary {
    pub terminal_id: String,
    pub cwd: String,
    pub title: String,
    pub cols: u16,
    pub rows: u16,
    pub created_at_rfc3339: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkspaceSummary {
    pub workspace_id: String,
    pub title: String,
    pub cwd: String,
    pub git_branch: Option<String>,
    pub is_worktree: bool,
    pub mission_goal: Option<String>,
    pub project_root: Option<String>,
    pub source_cwd: Option<String>,
    pub board_revision: u64,
    pub is_curated: bool,
    pub updated_at_rfc3339: String,
    #[uniffi(default = None)]
    pub archived_at_rfc3339: Option<String>,
    #[uniffi(default = false)]
    pub background: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkspaceClusterSuggestion {
    pub target_workspace_id: String,
    pub target_workspace_title: String,
    pub confidence: f32,
    pub reason: String,
    pub auto_applied: bool,
    pub previous_workspace_id: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkspaceBoardSnapshot {
    pub workspace_id: String,
    pub content: String,
    pub revision: u64,
    pub updated_by: Option<String>,
    pub updated_at_rfc3339: String,
    pub board_path: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorkspaceEventKind {
    PeerJoined,
    PeerFinished,
    BoardUpdated,
    PeerMessage,
    FileEdited,
    ConflictWarning,
    ConflictResolved,
    WorkspaceMerged,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkspaceEvent {
    pub seq: u64,
    pub workspace_id: String,
    pub agent_id: Option<String>,
    pub agent_handle: Option<String>,
    pub kind: FfiWorkspaceEventKind,
    pub summary: String,
    pub file_path: Option<String>,
    pub created_at_rfc3339: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorkspaceOrganizePhase {
    Running,
    Completed,
    Failed,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkspaceOrganizeStatus {
    pub project_root: String,
    pub phase: FfiWorkspaceOrganizePhase,
    pub message: String,
    pub created_workspaces: u32,
    pub grouped_agents: u32,
    pub summarized_agents: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiProviderSubagentStatus {
    Running,
    Completed,
    Failed,
    Canceled,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiProviderSubagentDescriptor {
    pub subagent_id: String,
    pub parent_agent_id: String,
    pub parent_subagent_id: Option<String>,
    pub title: String,
    pub subtitle: Option<String>,
    pub status: FfiProviderSubagentStatus,
    pub created_at_rfc3339: String,
    pub updated_at_rfc3339: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiProviderSubagentEvent {
    pub seq: u64,
    pub parent_agent_id: String,
    pub subagent_id: String,
    pub timestamp_rfc3339: String,
    pub summary_text: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiScheduleKind {
    Schedule,
    Heartbeat,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiScheduleStatus {
    Active,
    Paused,
    Completed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiScheduleRunStatus {
    Running,
    Succeeded,
    Failed,
    Skipped,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiScheduleSpec {
    pub schedule_id: String,
    pub kind: FfiScheduleKind,
    pub name: String,
    pub cron_expr: String,
    pub timezone: Option<String>,
    pub prompt: String,
    pub status: FfiScheduleStatus,
    pub cwd: Option<String>,
    pub workspace_id: Option<String>,
    pub provider: Option<FfiProviderKind>,
    pub mode: Option<FfiSessionMode>,
    pub worktree: bool,
    pub archive_on_finish: bool,
    pub target_agent_id: Option<String>,
    pub max_runs: Option<u32>,
    pub run_count: u32,
    pub last_run_at_rfc3339: Option<String>,
    pub next_run_at_rfc3339: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiScheduleRunRecord {
    pub run_id: String,
    pub schedule_id: String,
    pub agent_id: Option<String>,
    pub workspace_id: Option<String>,
    pub status: FfiScheduleRunStatus,
    pub summary: Option<String>,
    pub error: Option<String>,
    pub started_at_rfc3339: String,
    pub finished_at_rfc3339: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiQueuedPrompt {
    pub queue_id: String,
    pub display_text: String,
    pub badges: Vec<FfiPromptBadge>,
    pub created_at_rfc3339: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiForegroundTurnPhase {
    Thinking,
    Working,
    Responding,
    Compacting,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAgentActivityState {
    Idle,
    Initializing,
    Thinking,
    Working,
    AwaitingPermission,
    WaitingForSubagent,
    WaitingForBackgroundTask,
    WaitingForTimer,
    WaitingForGoal,
    Error,
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct FfiAgentWaitingSummary {
    pub timers: u32,
    pub subagents: u32,
    pub background_tasks: u32,
    pub goals: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSessionTier {
    Conversation,
    Subagent,
    PersonalRouter,
    Automation,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAgentCard {
    pub agent_id: String,
    pub workspace_id: String,
    pub cwd: String,
    pub title: String,
    pub provider: FfiProviderKind,
    pub provider_label: String,
    pub model: Option<String>,
    pub effort: Option<FfiReasoningEffort>,
    pub fast_mode: bool,
    pub mode: FfiSessionMode,
    pub status_label: String,
    pub is_running: bool,
    pub has_background_tasks: bool,
    pub has_armed_timers: bool,
    pub has_running_subagents: bool,
    pub has_pending_async_work: bool,
    pub is_awaiting_permission: bool,
    pub parent_agent_id: Option<String>,
    pub parent_host_id: Option<String>,
    pub archived_at_rfc3339: Option<String>,
    pub handle: Option<String>,
    pub cluster_suggestion: Option<FfiWorkspaceClusterSuggestion>,
    pub worktree_branch: Option<String>,
    pub task_summary: Option<String>,
    pub forked_from_agent_id: Option<String>,
    pub forked_at_seq: Option<u64>,
    pub acp_agent_id: Option<String>,
    pub attention_label: Option<String>,
    pub latest_seq: u64,
    pub created_at_rfc3339: Option<String>,
    pub last_human_prompt_at_rfc3339: Option<String>,
    pub updated_at_rfc3339: String,
    pub is_pinned: bool,
    pub seen_seq: u64,
    pub is_unread: bool,
    pub queued_prompts: Vec<FfiQueuedPrompt>,
    pub labels: std::collections::HashMap<String, String>,
    pub is_personal_router: bool,
    #[uniffi(default = false)]
    pub is_foreground_running: bool,
    #[uniffi(default = false)]
    pub is_background_waiting: bool,
    #[uniffi(default = false)]
    pub supports_fast_mode: bool,
    #[uniffi(default = None)]
    pub waiting_on: Option<FfiAgentWaitingSummary>,
    #[uniffi(default = None)]
    pub foreground_started_at_ms: Option<i64>,
    #[uniffi(default = None)]
    pub activity_state: Option<FfiAgentActivityState>,
    #[uniffi(default = None)]
    pub foreground_phase: Option<FfiForegroundTurnPhase>,
    #[uniffi(default = None)]
    pub session_tier: Option<FfiSessionTier>,
    #[uniffi(default = false)]
    pub is_timer_waiting: bool,
    #[uniffi(default = false)]
    pub is_async_work_running: bool,
    #[uniffi(default = false)]
    pub is_session_in_flight: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiQuotaWindow {
    pub label: String,
    pub used_percent: f32,
    pub resets_at_rfc3339: Option<String>,
    pub unknown: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiQuotaProbeStatus {
    Ready,
    Unauthenticated,
    UnsupportedAuth,
    Error,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiProviderQuota {
    pub provider: FfiProviderKind,
    pub provider_label: String,
    pub status: FfiQuotaProbeStatus,
    pub account_slot_id: Option<String>,
    pub account_label: Option<String>,
    pub windows: Vec<FfiQuotaWindow>,
    pub credits_remaining: Option<f64>,
    pub error: Option<String>,
}
