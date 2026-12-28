// --- Turn-Coalesced Agent Stage FFI Types ---

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTurnFileDiffSummary {
    pub path: String,
    pub additions: u32,
    pub deletions: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTurnWorkCounts {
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorkSummaryClauseKind {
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

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiWorkSummaryClause {
    pub kind: FfiWorkSummaryClauseKind,
    pub count: u32,
    pub target: Option<String>,
    #[uniffi(default = false)]
    pub failed: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkSummaryResult {
    pub counts: FfiTurnWorkCounts,
    pub label: String,
    pub live_label: String,
    pub live_detail: Option<String>,
    pub label_includes_failure: bool,
    #[uniffi(default = [])]
    pub clauses: Vec<FfiWorkSummaryClause>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTurnCompactionItem {
    pub seq: u64,
    pub label: String,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum FfiTurnLiveSegment {
    StepGroup {
        key: String,
        first_seq: u64,
        items: Vec<FfiTimelineItem>,
        summary: FfiWorkSummaryResult,
        thought_duration_ms: Option<i64>,
        work_duration_ms: Option<i64>,
        started_at_ms: Option<i64>,
        latest_activity_ms: Option<i64>,
        has_following_content: bool,
        has_running_step: bool,
        work_ordinal: u32,
        fold_hint: Option<FfiTurnFoldHint>,
    },
    AssistantMessage {
        key: String,
        item: FfiTimelineItem,
    },
    AgentMessage {
        key: String,
        item: FfiTimelineItem,
    },
    Notice {
        key: String,
        item: FfiTimelineItem,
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

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiTurnFoldHint {
    pub threshold: u32,
    pub recent_visible: u32,
    pub hidden_count: u32,
    pub is_worked_only_foldable: bool,
    pub trailing_failure_start: Option<u32>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiStageTurn {
    pub key: String,
    pub turn_index: u32,
    pub anchor_seq: u64,
    pub user_prompt: Option<FfiTimelineItem>,
    pub agent_message: Option<FfiTimelineItem>,
    pub is_compaction_command: bool,
    pub folded_steps: Vec<FfiTimelineItem>,
    pub work_counts: FfiTurnWorkCounts,
    pub work_summary_label: String,
    pub work_summary_live_label: String,
    pub work_summary_live_detail: Option<String>,
    pub work_summary_includes_failure: bool,
    pub thought_duration_ms: Option<i64>,
    pub work_duration_ms: Option<i64>,
    pub turn_duration_ms: Option<i64>,
    pub terminal_reply: Option<FfiTimelineItem>,
    pub last_assistant_reply: Option<FfiTimelineItem>,
    pub notices: Vec<FfiTimelineItem>,
    pub compactions: Vec<FfiTurnCompactionItem>,
    pub live_segments: Vec<FfiTurnLiveSegment>,
    pub turn_diffs: Vec<FfiTurnFileDiffSummary>,
    pub has_error: bool,
    pub has_unrecovered_error: bool,
    pub has_active_item: bool,
    pub started_at_ms: Option<i64>,
    pub completed_at_ms: Option<i64>,
    pub latest_activity_ms: Option<i64>,
    pub latest_visible_progress_ms: Option<i64>,
    #[uniffi(default = None)]
    pub fold_hint: Option<FfiTurnFoldHint>,
    #[uniffi(default = None)]
    pub display_segments: Option<Vec<FfiTurnLiveSegment>>,
    #[uniffi(default = false)]
    pub has_visible_body: bool,
    #[uniffi(default = None)]
    pub fork_up_to_seq: Option<u64>,
    #[uniffi(default = None)]
    pub footer_reply_text: Option<String>,
    #[uniffi(default = None)]
    pub effective_work_duration_ms: Option<i64>,
    #[uniffi(default = None)]
    pub trailing_activity_started_at_ms: Option<i64>,
    #[uniffi(default = 0)]
    pub turn_revision: u64,
    #[uniffi(default = [])]
    pub work_summary_clauses: Vec<FfiWorkSummaryClause>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSessionTouchedFileAction {
    Created,
    Edited,
    Read,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSessionTouchedFile {
    pub path: String,
    pub display_path: String,
    pub action: FfiSessionTouchedFileAction,
    pub additions: u32,
    pub deletions: u32,
    pub last_seq: u64,
    #[uniffi(default = "")]
    pub short_label: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSessionBackgroundTaskKind {
    Shell,
    Wakeup,
    Timer,
    Queued,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSessionBackgroundTaskStatus {
    Running,
    Queued,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSessionBackgroundTask {
    pub id: String,
    pub kind: FfiSessionBackgroundTaskKind,
    pub title: String,
    pub subtitle: String,
    pub status: FfiSessionBackgroundTaskStatus,
    pub started_at_ms: Option<i64>,
    pub command: Option<String>,
    pub output_preview: Option<String>,
    pub log_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSubagentLineageStep {
    pub host_id: String,
    pub agent_id: String,
    pub title: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSessionPullRequest {
    pub url: String,
    pub number: u64,
    pub repo: String,
    pub title: Option<String>,
    pub last_seq: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSessionLink {
    pub url: String,
    pub label: String,
    pub host: String,
    pub last_seq: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSessionSubagentEntry {
    pub id: String,
    pub role: String,
    pub prompt_preview: String,
    pub status: FfiToolStatus,
    pub child_agent_id: Option<String>,
    pub provider_subagent_id: Option<String>,
    pub last_seq: u64,
    #[uniffi(default = None)]
    pub host_id: Option<String>,
    #[uniffi(default = None)]
    pub host_name: Option<String>,
    #[uniffi(default = None)]
    pub parent_agent_id: Option<String>,
    #[uniffi(default = None)]
    pub parent_host_id: Option<String>,
    #[uniffi(default = 0)]
    pub depth: u32,
    #[uniffi(default = [])]
    pub lineage: Vec<FfiSubagentLineageStep>,
    #[uniffi(default = None)]
    pub avatar_slug: Option<String>,
    #[uniffi(default = None)]
    pub provider: Option<FfiProviderKind>,
    #[uniffi(default = None)]
    pub model: Option<String>,
    #[uniffi(default = None)]
    pub updated_at_ms: Option<i64>,
}

use orbit_client_core::stage::SessionPlanStepStatus;

#[uniffi::remote(Enum)]
pub enum SessionPlanStepStatus {
    Pending,
    InProgress,
    Completed,
    Skipped,
    Failed,
}

use orbit_client_core::stage::SessionPlanStepView;

#[uniffi::remote(Record)]
pub struct SessionPlanStepView {
    pub id: String,
    pub title: String,
    pub status: SessionPlanStepStatus,

    pub active_form: Option<String>,
    pub updated_seq: u64,
}

use orbit_client_core::stage::SessionOutlinePromptView;

#[uniffi::remote(Record)]
pub struct SessionOutlinePromptView {
    pub seq: u64,
    pub preview: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSessionInsights {
    pub touched_files: Vec<FfiSessionTouchedFile>,
    pub background_tasks: Vec<FfiSessionBackgroundTask>,
    pub subagents: Vec<FfiSessionSubagentEntry>,
    pub detected_local_urls: Vec<String>,
    #[uniffi(default = [])]
    pub plan_steps: Vec<SessionPlanStepView>,
    #[uniffi(default = [])]
    pub outline_prompts: Vec<SessionOutlinePromptView>,
    #[uniffi(default = [])]
    pub ancestor_lineage: Vec<FfiSubagentLineageStep>,
    #[uniffi(default = [])]
    pub pull_requests: Vec<FfiSessionPullRequest>,
    #[uniffi(default = [])]
    pub detected_links: Vec<FfiSessionLink>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAgentStage {
    pub revision: u64,
    pub host_id: String,
    pub agent: Option<FfiAgentCard>,
    pub turns: Vec<FfiStageTurn>,
    pub pending_permissions: Vec<FfiTimelineItem>,
    pub pending_questions: Vec<FfiTimelineItem>,
    pub session_turn_diffs: Vec<FfiDiffFile>,
    pub insights: FfiSessionInsights,
    pub latest_seq: u64,
    #[uniffi(default = None)]
    pub pending_plan_approval: Option<FfiPendingPlanApproval>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPendingPlanApproval {
    pub seq: u64,
    pub request_id: String,
    pub title: String,
    pub plan_markdown: String,
    pub plan_title: Option<String>,
    pub plan_file_path: Option<String>,
    pub summary: Option<String>,
    pub allowed_prompts: Vec<String>,
    pub source: Option<String>,
    pub blocks: Vec<FfiRichBlock>,
    pub timestamp_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiStageTailSegmentPatch {
    pub turn_key: String,
    pub keep_live_prefix: u32,
    #[uniffi(default = None)]
    pub keep_display_prefix: Option<u32>,
    #[uniffi(default = false)]
    pub preserve_opening_items: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAgentStageDelta {
    pub revision: u64,
    pub host_id: String,
    pub agent: Option<FfiAgentCard>,
    pub replace_from_turn_index: u32,
    pub changed_turns: Vec<FfiStageTurn>,
    pub total_turn_count: u32,
    pub pending_permissions: Vec<FfiTimelineItem>,
    pub pending_questions: Vec<FfiTimelineItem>,
    pub session_turn_diffs: Vec<FfiDiffFile>,
    pub insights: FfiSessionInsights,
    pub latest_seq: u64,
    pub reset: bool,
    pub aux_revision: u64,
    pub aux_unchanged: bool,
    pub window_start_turn_index: u32,
    pub has_older_turns: bool,
    pub oldest_loaded_seq: u64,
    #[uniffi(default = false)]
    pub has_older_history: bool,
    #[uniffi(default = None)]
    pub active_turn_key: Option<String>,
    #[uniffi(default = None)]
    pub pending_plan_approval: Option<FfiPendingPlanApproval>,
    #[uniffi(default = None)]
    pub tail_segment_patch: Option<FfiStageTailSegmentPatch>,
}

// --- Unified Fleet Sidebar, Thread Prefs & Cross-Platform RPC FFI Types ---

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSidebarProjectSort {
    Recent,
    Alphabetical,
    Manual,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSidebarThreadFilter {
    All,
    ActiveUnread,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSidebarConversation {
    pub host_id: String,
    pub agent: FfiAgentCard,
    pub is_worktree: bool,
    pub is_pinned: bool,
    pub is_unread: bool,
    pub seen_seq: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSidebarWorkspaceGroup {
    pub workspace_id: String,
    pub title: String,
    pub mission_goal: Option<String>,
    pub cwd: String,
    pub git_branch: Option<String>,
    pub is_worktree: bool,
    pub board_revision: u64,
    pub has_conflict: bool,
    pub peer_count: u32,
    pub running_count: u32,
    #[uniffi(default = 0)]
    pub awaiting_count: u32,
    pub unread_count: u32,
    pub is_multi_agent: bool,
    pub is_curated: bool,
    pub conversations: Vec<FfiSidebarConversation>,
    #[uniffi(default = "")]
    pub scope_key: String,
    #[uniffi(default = false)]
    pub is_collapsed: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSidebarProjectGroup {
    pub id: String,
    pub host_id: String,
    pub name: String,
    pub primary_cwd: String,
    pub directories: Vec<String>,
    pub git_branch: Option<String>,
    pub is_git_repo: bool,
    pub nested_git_repos: Vec<FfiNestedGitRepo>,
    pub pinned_project_id: Option<String>,
    pub is_home_workspace: bool,
    pub sort_weight_ms: i64,
    pub sort_order_key: String,
    pub conversations: Vec<FfiSidebarConversation>,
    pub workspaces: Vec<FfiSidebarWorkspaceGroup>,
    pub unclassified_conversations: Vec<FfiSidebarConversation>,
    #[uniffi(default = [])]
    pub workspace_ids: Vec<String>,
    #[uniffi(default = "")]
    pub scope_key: String,
    #[uniffi(default = false)]
    pub is_collapsed: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiLaunchpadProject {
    pub id: String,
    pub host_id: String,
    pub name: String,
    pub path: String,
    pub branch: Option<String>,
    pub is_git_repo: bool,
    pub nested_git_repos: Vec<FfiNestedGitRepo>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFleetSidebar {
    pub revision: u64,
    pub projects: Vec<FfiSidebarProjectGroup>,
    pub launchpad_projects: Vec<FfiLaunchpadProject>,
    pub needs_attention: Vec<FfiSidebarConversation>,
    pub pinned_conversations: Vec<FfiSidebarConversation>,
    pub sort: FfiSidebarProjectSort,
    pub filter: FfiSidebarThreadFilter,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiActiveTurnSendBehavior {
    Queue,
    Steer,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiStepDisplayMode {
    AlwaysCollapsed,
    ExpandActive,
    AlwaysExpanded,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiClientUiPreferences {
    pub revision: u64,
    pub updated_at_ms: i64,
    pub sidebar_sort_mode: FfiSidebarProjectSort,
    pub sidebar_filter_mode: FfiSidebarThreadFilter,
    pub collapsed_project_ids: Vec<String>,
    pub collapsed_workspace_ids: Vec<String>,
    pub hidden_project_keys: Vec<String>,
    pub thread_manual_order: HashMap<String, Vec<String>>,
    pub active_turn_send_behavior: FfiActiveTurnSendBehavior,
    pub step_display_mode: FfiStepDisplayMode,
    pub coalesce_exploration: bool,
    pub default_session_mode: String,
    pub default_provider: Option<String>,
    pub default_model_by_provider: HashMap<String, String>,
    pub default_effort_by_provider: HashMap<String, String>,
    pub default_fast_mode_by_provider: HashMap<String, bool>,
    pub default_use_worktree: bool,
    pub worktree_branch_prefix: String,
    pub theme_mode: String,
    pub locale: String,
    pub enter_to_send: bool,
    pub notify_on_approval: bool,
    pub notify_on_turn_complete: bool,
    pub notify_on_agent_error: bool,
    pub notify_on_goal_finished: bool,
    pub notify_sound_enabled: bool,
    pub notify_quiet_hours_enabled: bool,
    pub notify_quiet_start_hour: u8,
    pub notify_quiet_end_hour: u8,
    pub pa_last_visit_ms: HashMap<String, i64>,
    pub dismissed_goal_ids: Vec<String>,
}

#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct FfiClientUiPreferencesPatch {
    #[uniffi(default = None)]
    pub sidebar_sort_mode: Option<FfiSidebarProjectSort>,
    #[uniffi(default = None)]
    pub sidebar_filter_mode: Option<FfiSidebarThreadFilter>,
    #[uniffi(default = None)]
    pub collapsed_project_ids: Option<HashMap<String, bool>>,
    #[uniffi(default = None)]
    pub collapsed_workspace_ids: Option<HashMap<String, bool>>,
    #[uniffi(default = None)]
    pub hidden_project_keys: Option<HashMap<String, bool>>,
    #[uniffi(default = None)]
    pub thread_manual_order: Option<HashMap<String, Vec<String>>>,
    #[uniffi(default = None)]
    pub active_turn_send_behavior: Option<FfiActiveTurnSendBehavior>,
    #[uniffi(default = None)]
    pub step_display_mode: Option<FfiStepDisplayMode>,
    #[uniffi(default = None)]
    pub coalesce_exploration: Option<bool>,
    #[uniffi(default = None)]
    pub default_session_mode: Option<String>,
    #[uniffi(default = None)]
    pub default_provider: Option<String>,
    #[uniffi(default = None)]
    pub default_use_worktree: Option<bool>,
    #[uniffi(default = None)]
    pub worktree_branch_prefix: Option<String>,
    #[uniffi(default = None)]
    pub theme_mode: Option<String>,
    #[uniffi(default = None)]
    pub locale: Option<String>,
    #[uniffi(default = None)]
    pub enter_to_send: Option<bool>,
    #[uniffi(default = None)]
    pub pa_last_visit_ms: Option<HashMap<String, i64>>,
    #[uniffi(default = None)]
    pub dismissed_goal_ids_add: Option<Vec<String>>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiThreadPrefSeed {
    pub host_id: String,
    pub agent_id: String,
    pub seen_seq: u64,
    pub is_pinned: bool,
    pub pinned_order: i64,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiStageActivityWavePartKind {
    AwaitingSubagents,
    RunningSubagents,
    BackgroundTasks,
    Timers,
    Goal,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiStageActivityWaveTone {
    Normal,
    Warning,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiStageActivityWavePrimarySection {
    Subagents,
    Tasks,
    Goals,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiStageActivityBackgroundTaskInput {
    pub id: String,
    pub kind: FfiSessionBackgroundTaskKind,
    #[uniffi(default = None)]
    pub title: Option<String>,
    #[uniffi(default = None)]
    pub command: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct FfiStageActivityWaveInput {
    #[uniffi(default = 0)]
    pub running_subagents_count: u32,
    #[uniffi(default = 0)]
    pub awaiting_subagents_count: u32,
    #[uniffi(default = [])]
    pub running_background_tasks: Vec<FfiStageActivityBackgroundTaskInput>,
    #[uniffi(default = 0)]
    pub armed_timers_count: u32,
    #[uniffi(default = false)]
    pub has_active_goal: bool,
    #[uniffi(default = false)]
    pub is_foreground_running: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiStageActivityWavePart {
    pub kind: FfiStageActivityWavePartKind,
    pub count: u32,
    pub tone: FfiStageActivityWaveTone,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiStageActivityWave {
    pub parts: Vec<FfiStageActivityWavePart>,
    pub secondary_hint: Option<String>,
    pub tone: FfiStageActivityWaveTone,
    pub primary_section: FfiStageActivityWavePrimarySection,
    pub awaiting_subagent_count: u32,
    pub running_subagent_count: u32,
    pub background_task_count: u32,
    pub armed_timer_count: u32,
    pub has_goal: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOverviewSideQuestionItemInput {
    pub id: String,
    pub question: String,
    #[uniffi(default = false)]
    pub is_streaming: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOverviewSideQuestionThreadInput {
    pub storage_key: String,
    pub thread_key: String,
    #[uniffi(default = false)]
    pub is_streaming: bool,
    #[uniffi(default = [])]
    pub entries: Vec<FfiOverviewSideQuestionItemInput>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOverviewSideQuestionEntry {
    pub id: String,
    pub storage_key: String,
    pub thread_key: String,
    pub thread_label: Option<String>,
    pub text: String,
    pub is_streaming: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiOverviewSideQuestionSummary {
    pub entries: Vec<FfiOverviewSideQuestionEntry>,
    pub any_streaming: bool,
}
