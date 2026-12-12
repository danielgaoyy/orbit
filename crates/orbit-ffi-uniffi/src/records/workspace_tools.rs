#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRewindAgentResult {
    pub agent: FfiAgentCard,
    pub restored_files: u32,
    pub restored_prompt: Option<String>,
    pub notice: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiForkAgentResult {
    pub agent: FfiAgentCard,
    pub workspace: Option<FfiWorkspaceSummary>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorktreeHandoffDirection {
    WorktreeToLocal,
    LocalToWorktree,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWorktreeHandoffMode {
    Apply,
    Move,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiHandoffFileChange {
    pub path: String,
    pub status: String,
    pub insertions: u32,
    pub deletions: u32,
    pub is_untracked: bool,
    pub has_conflict: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorktreeHandoffPreview {
    pub direction: FfiWorktreeHandoffDirection,
    pub source_cwd: String,
    pub target_cwd: String,
    pub source_branch: Option<String>,
    pub target_branch: Option<String>,
    pub commit_count: u32,
    pub files: Vec<FfiHandoffFileChange>,
    pub total_insertions: u32,
    pub total_deletions: u32,
    pub target_dirty: bool,
    pub conflicts: Vec<String>,
    pub can_apply_cleanly: bool,
    pub warning: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorktreeHandoffOutcome {
    pub direction: FfiWorktreeHandoffDirection,
    pub mode: FfiWorktreeHandoffMode,
    pub applied_files: u32,
    pub backup_ref: Option<String>,
    pub target_workspace: Option<FfiWorkspaceSummary>,
    pub target_cwd: String,
    pub had_conflicts: bool,
    pub conflict_files: Vec<String>,
    pub summary: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkspaceFile {
    pub host_id: String,
    pub cwd: String,
    pub path: String,
    pub resolved_path: String,
    pub language: String,
    pub content_kind: String,
    pub mime_type: Option<String>,
    pub content: String,
    pub size_bytes: u64,
    pub truncated: bool,
    pub etag: Option<String>,
    pub mtime_unix_ms: Option<i64>,
    pub writable: bool,
    pub line_ending: Option<String>,
    pub highlighted_lines: Vec<FfiHighlightedLine>,
    pub markdown_blocks: Vec<FfiRichBlock>,
    #[uniffi(default = 0)]
    pub offset_bytes: u64,
    #[uniffi(default = 0)]
    pub next_offset_bytes: u64,
    #[uniffi(default = false)]
    pub etag_mismatch: bool,
    #[uniffi(default = false)]
    pub highlight_truncated: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMediaUrl {
    pub url: String,
    pub modality: String,
    pub mime_type: String,
    pub filename: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkspaceFileConflict {
    pub current_etag: String,
    pub current_content: Option<String>,
    pub current_size_bytes: u64,
    pub current_mtime_unix_ms: Option<i64>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkspaceFileWriteResult {
    pub host_id: String,
    pub cwd: String,
    pub path: String,
    pub etag: String,
    pub size_bytes: u64,
    pub mtime_unix_ms: Option<i64>,
    pub conflict: Option<FfiWorkspaceFileConflict>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWorkspaceEntryMutationResult {
    pub host_id: String,
    pub cwd: String,
    pub path: String,
    pub new_path: Option<String>,
    pub action: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiDiagramKind {
    Mermaid,
    Svg,
    Graphviz,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiDiagramTheme {
    Light,
    Dark,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRenderDiagramRequest {
    pub kind: FfiDiagramKind,
    pub source: String,
    pub theme: FfiDiagramTheme,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRenderDiagramView {
    pub kind: FfiDiagramKind,
    pub theme: FfiDiagramTheme,
    pub svg: Option<String>,
    pub width: f32,
    pub height: f32,
    pub error: Option<String>,
    pub diagram_type_label: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAskSideQuestionRequest {
    pub host_id: String,
    pub agent_id: Option<String>,
    pub cwd: String,
    pub provider: FfiProviderKind,
    pub acp_agent_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<FfiReasoningEffort>,
    pub fast_mode: Option<bool>,
    pub question: String,
    pub context_summary: String,
    pub force_fresh_fork: bool,
    pub entry_id: Option<String>,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum FfiSideQuestionEvent {
    Delta {
        request_id: String,
        text_delta: String,
    },
    Done {
        request_id: String,
        full_text: String,
        error: Option<String>,
        cancelled: bool,
    },
    Rich {
        request_id: String,
        event_json: String,
    },
}

#[uniffi::export(with_foreign)]
pub trait SideQuestionListener: Send + Sync {
    fn on_side_question_event(&self, event: FfiSideQuestionEvent);
}

// --- Git Review & Terminal Grid ---

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiGitFileEntry {
    pub path: String,
    pub status: String,
    pub staged: bool,
    pub untracked: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiGitReview {
    pub revision: u64,
    pub host_id: String,
    pub cwd: String,
    pub is_git_repo: bool,
    pub branch: Option<String>,
    pub upstream: Option<String>,
    pub ahead: u32,
    pub behind: u32,
    pub selected_path: Option<String>,
    pub status_reverify_pending: bool,
    pub raw_diff: String,
    pub changed_files: Vec<FfiGitFileEntry>,
    pub diff_files: Vec<FfiDiffFile>,
    #[uniffi(default = false)]
    pub staged: bool,
    #[uniffi(default = 0)]
    pub diff_revision: u64,
    #[uniffi(default = false)]
    pub diff_in_flight: bool,
    #[uniffi(default = 0)]
    pub status_revision: u64,
    #[uniffi(default = 0)]
    pub status_identity_epoch: u64,
    #[uniffi(default = 0)]
    pub cwd_identity_epoch: u64,
    #[uniffi(default = 0)]
    pub last_diff_error_revision: u64,
    #[uniffi(default = 0)]
    pub last_diff_error_status_revision: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTerminalSpan {
    pub text: String,
    pub fg_hex: String,
    pub bg_hex: Option<String>,
    pub bold: bool,
    pub underline: bool,
    pub inverse: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTerminalRow {
    pub row_index: u16,
    pub spans: Vec<FfiTerminalSpan>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTerminalScreen {
    pub cols: u16,
    pub rows: u16,
    pub cursor_row: u16,
    pub cursor_col: u16,
    pub rows_data: Vec<FfiTerminalRow>,
    #[uniffi(default = [])]
    pub scrollback_lines: Vec<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiStagedAttachment {
    pub path: String,
    pub filename: String,
    pub size_bytes: u64,
}
