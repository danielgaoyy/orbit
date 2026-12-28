#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiTimerCondition {
    Never,
    AnyMessage,
    Sender { sender_id: String },
    AllSubagentsSettled,
    AllPeersSettled,
    FileChanged { path: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiConditionalTimerState {
    Armed,
    Fired,
    CanceledEarly,
    CanceledManual,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiConditionalTimerRecord {
    pub timer_id: String,
    pub agent_id: String,
    pub workspace_id: String,
    pub prompt: String,
    pub duration_seconds: u64,
    pub condition: FfiTimerCondition,
    pub condition_label: String,
    pub state: FfiConditionalTimerState,
    pub created_at_ms: u64,
    pub fire_at_ms: u64,
    pub resolved_at_ms: Option<u64>,
    pub resolved_reason: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiGoalStatus {
    Running,
    Verifying,
    Paused,
    Succeeded,
    Failed,
    Canceled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiGoalControlAction {
    Pause,
    Resume,
    Cancel,
    VerifyNow,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiGoalCriterion {
    pub id: String,
    pub label: String,
    pub passed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiGoalRunRecord {
    pub goal_id: String,
    pub agent_id: String,
    pub workspace_id: String,
    pub objective: String,
    pub criteria: Vec<FfiGoalCriterion>,
    pub verify_command: Option<String>,
    pub max_iterations: u32,
    pub current_iteration: u32,
    pub max_duration_secs: u64,
    pub status: FfiGoalStatus,
    pub last_verify_exit_code: Option<i32>,
    pub last_verify_output: Option<String>,
    pub consecutive_identical_failures: u32,
    pub pause_reason: Option<String>,
    pub paused_by_user: bool,
    pub active_duration_secs: u64,
    pub started_at_ms: u64,
    pub updated_at_ms: u64,
    pub finished_at_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMonitorKind {
    CommandStream {
        command: String,
        args: Vec<String>,
        pattern: Option<String>,
    },
    LogFileTail {
        path: String,
        pattern: String,
    },
    HttpHealth {
        url: String,
        expect_status: u16,
        interval_secs: u64,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMonitorStatus {
    Active,
    Paused,
    Triggered,
    Stopped,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiMonitorWatchRecord {
    pub monitor_id: String,
    pub agent_id: String,
    pub name: String,
    pub kind: FfiMonitorKind,
    pub status: FfiMonitorStatus,
    pub match_count: u64,
    pub last_event_preview: Option<String>,
    pub last_triggered_at_ms: Option<u64>,
    pub expires_at_ms: Option<u64>,
    pub created_at_ms: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorkflowKind {
    BatchCsv,
    Dag,
    BestOfN,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorkflowRunStatus {
    Pending,
    Running,
    Succeeded,
    PartialFailure,
    Failed,
    Canceled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorkflowStepStatus {
    Pending,
    Running,
    Verifying,
    Succeeded,
    Failed,
    Canceled,
    Skipped,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiWorkflowStepRecord {
    pub run_id: String,
    pub step_id: String,
    pub name: String,
    pub status: FfiWorkflowStepStatus,
    pub depends_on: Vec<String>,
    pub agent_id: Option<String>,
    pub worktree_cwd: Option<String>,
    pub provider: FfiProviderKind,
    pub model: Option<String>,
    pub output_preview: Option<String>,
    pub diff_additions: u32,
    pub diff_deletions: u32,
    pub diff_files: u32,
    pub verify_passed: Option<bool>,
    pub verify_output: Option<String>,
    pub error: Option<String>,
    pub is_winner: bool,
    pub started_at_ms: Option<u64>,
    pub finished_at_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiWorkflowRunRecord {
    pub run_id: String,
    pub name: String,
    pub kind: FfiWorkflowKind,
    pub workspace_cwd: String,
    pub owner_agent_id: Option<String>,
    pub status: FfiWorkflowRunStatus,
    pub max_concurrency: u32,
    pub verify_command: Option<String>,
    pub winner_step_id: Option<String>,
    pub steps: Vec<FfiWorkflowStepRecord>,
    pub created_at_ms: u64,
    pub updated_at_ms: u64,
    pub finished_at_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPushRegistrationStatus {
    pub platform: String,
    pub token_registered: bool,
    pub token_preview: Option<String>,
    pub relay_sync_supported: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorkspaceScriptKind {
    Command,
    Service,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorkspaceScriptStatus {
    Stopped,
    Running,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiWorkspaceScriptInfo {
    pub workspace_id: String,
    pub name: String,
    pub command: String,
    pub kind: FfiWorkspaceScriptKind,
    pub status: FfiWorkspaceScriptStatus,
    pub terminal_id: Option<String>,
    pub port: Option<u16>,
    pub proxy_url: Option<String>,
    pub last_error: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiHostDetail {
    pub revision: u64,
    pub host: FfiHostCard,
    pub discovered_projects: Vec<FfiDiscoveredProject>,
    pub directory_listing: Option<FfiDirectoryListing>,
    pub provider_catalogs: Vec<FfiProviderModelCatalog>,
    pub workspaces: Vec<FfiWorkspaceSummary>,
    pub agents: Vec<FfiAgentCard>,
    pub archived_agents: Vec<FfiAgentCard>,
    pub last_created_agent_id: Option<String>,
    pub replaced_optimistic_agents: HashMap<String, String>,
    pub quotas: Vec<FfiProviderQuota>,
    pub terminals: Vec<FfiTerminalSummary>,
    pub active_terminal_id: Option<String>,
    pub active_terminal_slot: u8,
    pub schedules: Vec<FfiScheduleSpec>,
    pub provider_subagents: HashMap<String, Vec<FfiProviderSubagentDescriptor>>,
    pub git_repos_by_cwd: HashMap<String, FfiGitReposInspection>,
    pub workspace_boards: HashMap<String, FfiWorkspaceBoardSnapshot>,
    pub workspace_events: HashMap<String, Vec<FfiWorkspaceEvent>>,
    pub workspace_organize_status: HashMap<String, FfiWorkspaceOrganizeStatus>,
    pub acp_agents: Vec<FfiAcpAgentAvailability>,
    pub artifacts: Vec<FfiArtifactSummary>,
    pub conditional_timers: Vec<FfiConditionalTimerRecord>,
    pub goal_runs: Vec<FfiGoalRunRecord>,
    pub monitor_watches: Vec<FfiMonitorWatchRecord>,
    pub workflow_runs: Vec<FfiWorkflowRunRecord>,
    #[uniffi(default = [])]
    pub archived_workspaces: Vec<FfiWorkspaceSummary>,
    #[uniffi(default = None)]
    pub workspace_scripts: Option<HashMap<String, Vec<FfiWorkspaceScriptInfo>>>,
    #[uniffi(default = None)]
    pub account_slots_snapshot_json: Option<String>,
    #[uniffi(default = None)]
    pub account_slots_snapshot: Option<FfiAccountSlotsSnapshot>,
    #[uniffi(default = None)]
    pub provider_readiness_json: Option<String>,
    #[uniffi(default = None)]
    pub cli_install_jobs_json: Option<String>,
    #[uniffi(default = [])]
    pub managed_skills: Vec<crate::harmony_parity::FfiManagedSkillRecord>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiArtifactKind {
    Markdown,
    Html,
    Code,
    Svg,
    Mermaid,
    McpApp,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiArtifactSummary {
    pub artifact_id: String,
    pub workspace_id: String,
    pub agent_id: Option<String>,
    pub title: String,
    pub kind: FfiArtifactKind,
    pub language: Option<String>,
    pub mime_type: Option<String>,
    pub resource_uri: Option<String>,
    pub version: u32,
    pub byte_len: u64,
    pub created_at_rfc3339: String,
    pub updated_at_rfc3339: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiArtifactRevisionMeta {
    pub version: u32,
    pub created_at_rfc3339: String,
    pub summary_note: Option<String>,
    pub byte_len: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiArtifactDetail {
    pub summary: FfiArtifactSummary,
    pub content: String,
    pub revisions: Vec<FfiArtifactRevisionMeta>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiUpsertArtifactRequest {
    pub host_id: String,
    pub artifact_id: Option<String>,
    pub workspace_id: String,
    pub agent_id: Option<String>,
    pub title: String,
    pub kind: FfiArtifactKind,
    pub language: Option<String>,
    pub mime_type: Option<String>,
    pub resource_uri: Option<String>,
    pub content: String,
    pub summary_note: Option<String>,
}
