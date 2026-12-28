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
    #[uniffi(default = None)]
    pub context_window_label: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiExternalLinkClassification {
    Unsupported,
    PublicWeb,
    LocalOrPrivateWeb,
    NonWebScheme,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiOrbitLinkTarget {
    Anchor {
        fragment: String,
    },
    External {
        url: String,
    },
    Browser {
        url: String,
    },
    File {
        raw_path: String,
        start_line: Option<u32>,
        end_line: Option<u32>,
        column: Option<u32>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiInlineArtifactDirective {
    pub id: Option<String>,
    pub title: Option<String>,
    pub resource_uri: Option<String>,
    pub index: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiComposerPromptDispatchAction {
    SendIdle,
    Steer,
    EnqueueServer,
    EnqueueLocal,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct FfiComposerPromptDispatchInput {
    #[uniffi(default = false)]
    pub has_active_agent: bool,
    #[uniffi(default = false)]
    pub is_foreground_running: bool,
    #[uniffi(default = false)]
    pub is_awaiting_permission: bool,
    #[uniffi(default = false)]
    pub has_pending_permissions: bool,
    #[uniffi(default = false)]
    pub has_pending_questions: bool,
    #[uniffi(default = false)]
    pub supports_server_queue: bool,
    #[uniffi(default = false)]
    pub wants_steer: bool,
    #[uniffi(default = false)]
    pub is_voice: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSanitizedComposerDraft {
    pub text: String,
    pub original_bytes: u32,
    pub sanitized_bytes: u32,
    pub truncated: bool,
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
    #[uniffi(default = None)]
    pub command_invocation: Option<FfiSlashCommandInvocation>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSendPromptRequest {
    pub host_id: String,
    pub agent_id: String,
    pub prompt: String,
    pub display_prompt: Option<String>,
    pub badges: Vec<FfiPromptBadge>,
    #[uniffi(default = None)]
    pub command_invocation: Option<FfiSlashCommandInvocation>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSlashCommandInvocation {
    #[uniffi(default = None)]
    pub command_skill_id: Option<String>,
    #[uniffi(default = "")]
    pub command_args: String,
    #[uniffi(default = [])]
    pub skill_ids: Vec<String>,
    #[uniffi(default = None)]
    pub review_scope_kind: Option<String>,
    #[uniffi(default = None)]
    pub review_scope_target: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiRuntimeMcpPromptInput {
    pub server_name: String,
    pub prompt_name: String,
    #[uniffi(default = "")]
    pub description: String,
    #[uniffi(default = None)]
    pub argument_hint: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiRuntimeProviderCommandInput {
    pub name: String,
    #[uniffi(default = "")]
    pub description: String,
    #[uniffi(default = None)]
    pub argument_hint: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiCommandCatalogQuery {
    #[uniffi(default = None)]
    pub host_id: Option<String>,
    #[uniffi(default = None)]
    pub cwd: Option<String>,
    #[uniffi(default = None)]
    pub agent_id: Option<String>,
    #[uniffi(default = None)]
    pub acp_agent_id: Option<String>,
    #[uniffi(default = "")]
    pub query: String,
    pub platform: FfiClientPlatform,
    #[uniffi(default = false)]
    pub is_draft_session: bool,
    #[uniffi(default = None)]
    pub provider: Option<FfiProviderKind>,
    #[uniffi(default = None)]
    pub model: Option<String>,
    #[uniffi(default = None)]
    pub active_mode: Option<FfiSessionMode>,
    #[uniffi(default = false)]
    pub fast_mode_enabled: bool,
    #[uniffi(default = false)]
    pub has_active_goal: bool,
    #[uniffi(default = 0)]
    pub active_loop_count: u32,
    #[uniffi(default = false)]
    pub supports_command_kernel_v2: bool,
    #[uniffi(default = [])]
    pub managed_skills: Vec<crate::harmony_parity::FfiManagedSkillRecord>,
    #[uniffi(default = [])]
    pub mcp_prompts: Vec<FfiRuntimeMcpPromptInput>,
    #[uniffi(default = [])]
    pub provider_commands: Vec<FfiRuntimeProviderCommandInput>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSlashCommandDescriptor {
    pub id: String,
    pub command: String,
    pub insert_text: String,
    pub label: String,
    pub description: String,
    pub argument_hint: Option<String>,
    pub category: String,
    pub tier: String,
    pub source: String,
    pub source_badge: Option<String>,
    pub action_kind: String,
    pub icon_key: String,
    pub shortcut_key: Option<String>,
    pub keywords: Vec<String>,
    pub aliases: Vec<String>,
    pub is_active: bool,
    pub available_in_draft: bool,
    pub disabled_reason: Option<String>,
    pub skill_id: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiResolveSlashInputRequest {
    #[uniffi(default = None)]
    pub host_id: Option<String>,
    #[uniffi(default = None)]
    pub cwd: Option<String>,
    #[uniffi(default = None)]
    pub agent_id: Option<String>,
    #[uniffi(default = None)]
    pub acp_agent_id: Option<String>,
    pub raw_text: String,
    #[uniffi(default = [])]
    pub contexts: Vec<FfiComposerContextInput>,
    #[uniffi(default = [])]
    pub quotes: Vec<FfiComposerQuoteInput>,
    #[uniffi(default = [])]
    pub pastes: Vec<FfiComposerPasteInput>,
    pub platform: FfiClientPlatform,
    #[uniffi(default = false)]
    pub is_draft_session: bool,
    #[uniffi(default = true)]
    pub is_from_human: bool,
    #[uniffi(default = None)]
    pub provider: Option<FfiProviderKind>,
    #[uniffi(default = None)]
    pub active_mode: Option<FfiSessionMode>,
    #[uniffi(default = false)]
    pub fast_mode_enabled: bool,
    #[uniffi(default = false)]
    pub supports_command_kernel_v2: bool,
    #[uniffi(default = [])]
    pub managed_skills: Vec<crate::harmony_parity::FfiManagedSkillRecord>,
    #[uniffi(default = [])]
    pub mcp_prompts: Vec<FfiRuntimeMcpPromptInput>,
    #[uniffi(default = [])]
    pub provider_commands: Vec<FfiRuntimeProviderCommandInput>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiResolvedSlashPlan {
    pub kind: String,
    pub leading_command: Option<String>,
    pub subaction: Option<String>,
    pub wire_prompt: String,
    pub display_prompt: String,
    pub badges: Vec<FfiPromptBadge>,
    pub command_invocation: Option<FfiSlashCommandInvocation>,
    pub effective_mode_override: Option<FfiSessionMode>,
    pub force_queue_if_busy_non_plan: bool,
    pub target_mode: Option<FfiSessionMode>,
    pub target_model: Option<String>,
    pub target_effort: Option<FfiReasoningEffort>,
    pub fast_mode_enabled: Option<bool>,
    pub argument_text: String,
    pub focus: Option<String>,
    pub follow_up_prompt: Option<String>,
    pub fork_worktree: bool,
    pub fork_branch: Option<String>,
    pub rewind_steps: Option<u32>,
    pub cron_expr: Option<String>,
    pub loop_prompt: Option<String>,
    pub max_runs: Option<u32>,
    pub interval_label: Option<String>,
    pub duration_secs: Option<u64>,
    pub monitor_note: Option<String>,
    pub panel: Option<String>,
    pub terminal_command: Option<String>,
    pub browser_url: Option<String>,
    pub diff_staged: bool,
    pub error_message: Option<String>,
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
