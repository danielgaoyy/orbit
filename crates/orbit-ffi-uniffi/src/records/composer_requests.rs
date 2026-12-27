// --- Client Bridge Protocol v2 Canonical Records & Requests ---

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiBridgeInfo {
    pub protocol_version: u32,
    pub core_version: String,
    pub capabilities: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiClientPlatform {
    Desktop,
    Ios,
    Android,
    Harmony,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSlashDirective {
    Plan,
    Goal,
    Review,
    Compact,
    Orbit,
    OrbitHandoff,
    OrbitCommittee,
    OrbitAdvisor,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSlashCommand {
    pub id: String,
    pub command: String,
    pub label: String,
    pub description: String,
    pub shortcut_key: Option<String>,
    pub icon_key: String,
    pub keywords: Vec<String>,
    pub desktop_only: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPickedElementBox {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum FfiComposerContextInput {
    Image {
        path: String,
        filename: String,
    },
    Pdf {
        path: String,
        filename: String,
    },
    Audio {
        path: String,
        filename: String,
    },
    Video {
        path: String,
        filename: String,
    },
    StagedFile {
        path: String,
        filename: String,
    },
    WorkspaceFile {
        path: String,
    },
    GitDiff {
        staged: bool,
        label: String,
        diff_text: Option<String>,
    },
    TerminalOutput {
        label: String,
        content: String,
    },
    AssistantQuote {
        label: String,
        content: String,
    },
    WorkspacePeer {
        handle: String,
        summary: String,
    },
    CodeSymbol {
        name: String,
        symbol_kind: String,
        path: String,
        start_line: u32,
        end_line: u32,
        signature: Option<String>,
        container: Option<String>,
        language: String,
        snippet: Option<String>,
    },
    DomElement {
        selector: String,
        tag: String,
        text_preview: String,
        attributes: HashMap<String, String>,
        computed_box: Option<FfiPickedElementBox>,
        outer_html_excerpt: String,
        page_url: String,
    },
    WorkspaceFolder {
        path: String,
        file_count: u32,
        tree_summary: Option<String>,
    },
    PullRequest {
        number: u32,
        title: String,
        url: Option<String>,
        state: Option<String>,
        head_ref: Option<String>,
        base_ref: Option<String>,
        summary: Option<String>,
    },
    WebUrl {
        url: String,
        label: Option<String>,
    },
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiComposerQuoteInput {
    pub path: String,
    pub line_number: Option<u32>,
    pub code: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiComposerPasteInput {
    pub label: String,
    pub filename: Option<String>,
    pub content: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiComposePromptRequest {
    pub provider: FfiProviderKind,
    pub raw_text: String,
    pub explicit_directive: Option<FfiSlashDirective>,
    pub host_id: Option<String>,
    pub cwd: Option<String>,
    pub contexts: Vec<FfiComposerContextInput>,
    pub quotes: Vec<FfiComposerQuoteInput>,
    pub pastes: Vec<FfiComposerPasteInput>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiFastModeSlashAction {
    Toggle,
    Enable,
    Disable,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiComposedPrompt {
    pub wire_prompt: String,
    pub display_prompt: String,
    pub badges: Vec<FfiPromptBadge>,
    pub effective_directive: Option<FfiSlashDirective>,
    pub is_compact: bool,
    pub is_btw: bool,
    pub btw_question: Option<String>,
    pub is_fork: bool,
    pub fork_worktree: bool,
    pub fork_branch: Option<String>,
    pub fork_prompt: Option<String>,
    pub fast_mode_action: Option<FfiFastModeSlashAction>,
    pub is_empty: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMentionCandidate {
    pub key: String,
    pub kind: String,
    pub token_label: String,
    pub title: String,
    pub subtitle: String,
    pub file_path: String,
    pub git_status: String,
    pub score: i32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMentionRankRequest {
    pub host_id: String,
    pub cwd: String,
    pub query: String,
    pub limit: u32,
    #[uniffi(default = None)]
    pub workspace_id: Option<String>,
    #[uniffi(default = None)]
    pub active_agent_id: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiModelSelectionRequest {
    pub host_id: Option<String>,
    pub provider: FfiProviderKind,
    pub desired_model: Option<String>,
    pub desired_effort: Option<FfiReasoningEffort>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiResolvedModelSelection {
    pub provider: FfiProviderKind,
    pub catalog: FfiProviderModelCatalog,
    pub selected_model_id: Option<String>,
    pub selected_model_label: String,
    pub selected_effort: Option<FfiReasoningEffort>,
    pub selected_effort_label: Option<String>,
    pub thinking_options: Vec<FfiThinkingOptionSpec>,
    pub supports_fast_mode: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAcpRegistryRefreshResult {
    pub agents: Vec<FfiAcpAgentAvailability>,
    pub warning: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiCreateSessionRequest {
    pub host_id: String,
    pub cwd: String,
    pub extra_dirs: Vec<String>,
    pub provider: FfiProviderKind,
    pub acp_agent_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<FfiReasoningEffort>,
    pub fast_mode: Option<bool>,
    pub mode: FfiSessionMode,
    pub initial_prompt: String,
    pub initial_display_prompt: Option<String>,
    pub initial_badges: Vec<FfiPromptBadge>,
    pub worktree_branch: Option<String>,
    #[uniffi(default = None)]
    pub workspace_id: Option<String>,
    #[uniffi(default = None)]
    pub handle: Option<String>,
    #[uniffi(default = None)]
    pub auto_cluster: Option<bool>,
    #[uniffi(default = None)]
    pub account_slot_id: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSendPromptRequest {
    pub host_id: String,
    pub agent_id: String,
    pub prompt: String,
    pub display_prompt: Option<String>,
    pub badges: Vec<FfiPromptBadge>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiUpdateHostConfigRequest {
    pub host_id: String,
    pub custom_name: Option<String>,
    pub route_mode: Option<FfiHostRouteMode>,
    pub ssh_alias: Option<String>,
    pub remote_daemon_port: Option<u16>,
    pub custom_direct_endpoint: Option<String>,
    pub relay_url: Option<String>,
    pub reconnect: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFleetSidebarRequest {
    pub sort: FfiSidebarProjectSort,
    pub filter: FfiSidebarThreadFilter,
    pub query: String,
    pub active_host_id: Option<String>,
    pub active_agent_id: Option<String>,
    pub active_cwd: Option<String>,
    #[uniffi(default = false)]
    pub use_persisted_prefs: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAgentStageDeltaRequest {
    pub host_id: String,
    pub agent_id: String,
    pub since_revision: u64,
    pub since_aux_revision: Option<u64>,
    pub turn_limit: Option<u32>,
    pub since_window_start_turn_index: Option<u32>,
    #[uniffi(default = None)]
    pub known_tail_turn_key: Option<String>,
    #[uniffi(default = None)]
    pub known_tail_live_segment_count: Option<u32>,
    #[uniffi(default = None)]
    pub known_tail_display_segment_count: Option<u32>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRewindAgentRequest {
    pub host_id: String,
    pub agent_id: String,
    pub to_before_seq: u64,
    pub restore_files: bool,
    #[uniffi(default = None)]
    pub restore_paths: Option<Vec<String>>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPrimaryRouterSelection {
    pub host_id: String,
    pub agent_id: Option<String>,
    pub updated_at_ms: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiForkAgentRequest {
    pub host_id: String,
    pub source_agent_id: String,
    pub up_to_seq: Option<u64>,
    pub worktree: bool,
    pub branch: Option<String>,
    pub base_ref: Option<String>,
    pub title: Option<String>,
    pub initial_prompt: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPreviewWorktreeHandoffRequest {
    pub host_id: String,
    pub workspace_id: String,
    pub source_agent_id: Option<String>,
    pub direction: FfiWorktreeHandoffDirection,
    pub target_workspace_id: Option<String>,
    pub include_committed: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiExecuteWorktreeHandoffRequest {
    pub host_id: String,
    pub workspace_id: String,
    pub source_agent_id: Option<String>,
    pub direction: FfiWorktreeHandoffDirection,
    pub mode: FfiWorktreeHandoffMode,
    pub target_workspace_id: Option<String>,
    pub include_committed: bool,
    pub branch: Option<String>,
    pub allow_three_way_conflicts: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiReadWorkspaceFileRequest {
    pub host_id: String,
    pub cwd: String,
    pub path: String,
    #[uniffi(default = None)]
    pub offset_bytes: Option<u64>,
    #[uniffi(default = None)]
    pub max_bytes: Option<u64>,
    #[uniffi(default = None)]
    pub expected_etag: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWriteWorkspaceFileRequest {
    pub host_id: String,
    pub cwd: String,
    pub path: String,
    pub content: String,
    pub expected_etag: Option<String>,
    pub force: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiCreateWorkspaceEntryRequest {
    pub host_id: String,
    pub cwd: String,
    pub path: String,
    pub is_dir: bool,
    pub initial_content: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRenameWorkspaceEntryRequest {
    pub host_id: String,
    pub cwd: String,
    pub old_path: String,
    pub new_path: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDeleteWorkspaceEntryRequest {
    pub host_id: String,
    pub cwd: String,
    pub path: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSpawnWorkspacePeerRequest {
    pub host_id: String,
    pub workspace_id: String,
    pub cwd: String,
    pub extra_dirs: Vec<String>,
    pub provider: FfiProviderKind,
    pub acp_agent_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<FfiReasoningEffort>,
    pub fast_mode: Option<bool>,
    pub mode: FfiSessionMode,
    pub initial_prompt: String,
    pub worktree_branch: Option<String>,
    pub handle: Option<String>,
    pub profile_id: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiCreateScheduleRequest {
    pub host_id: String,
    pub name: String,
    pub cron_expr: String,
    pub timezone: Option<String>,
    pub prompt: String,
    pub cwd: String,
    pub workspace_id: Option<String>,
    pub provider: FfiProviderKind,
    pub acp_agent_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<FfiReasoningEffort>,
    pub fast_mode: bool,
    pub mode: FfiSessionMode,
    pub worktree: bool,
    pub archive_on_finish: bool,
    pub max_runs: Option<u32>,
}
