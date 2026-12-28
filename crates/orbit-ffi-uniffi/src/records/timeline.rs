// --- Rich Markdown, Code Highlighting & Diff Records ---

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPromptBadge {
    pub kind: String,
    pub label: String,
    pub path: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiInlineSpan {
    pub text: String,
    pub bold: bool,
    pub italic: bool,
    pub strikethrough: bool,
    pub inline_code: bool,
    pub link_url: Option<String>,
    pub math_ml: Option<String>,
    #[uniffi(default = None)]
    pub math_unicode: Option<String>,
    #[uniffi(default = false)]
    pub math_complex: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiHighlightedToken {
    pub text: String,
    pub fg_hex: String,
    pub bold: bool,
    pub italic: bool,
    #[uniffi(default = None)]
    pub light_fg_hex: Option<String>,
    /// Packed `0x01RRGGBB` foreground color (`0` when absent or synthetic-hex fallback).
    #[uniffi(default = 0)]
    pub fg_rgb: u32,
    /// Packed `0x01RRGGBB` light-theme foreground color (`0` when absent).
    #[uniffi(default = 0)]
    pub light_fg_rgb: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiHighlightedLine {
    pub line_number: u32,
    pub tokens: Vec<FfiHighlightedToken>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiTableAlignment {
    None,
    Left,
    Center,
    Right,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTableCell {
    pub spans: Vec<FfiInlineSpan>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTableRow {
    pub cells: Vec<FfiTableCell>,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum FfiRichBlock {
    Heading {
        level: u8,
        spans: Vec<FfiInlineSpan>,
    },
    Paragraph {
        spans: Vec<FfiInlineSpan>,
    },
    CodeBlock {
        language: String,
        raw_code: String,
        lines: Vec<FfiHighlightedLine>,
        diagram_kind: Option<String>,
        content_hash: String,
    },
    ListItem {
        ordered: bool,
        index: u32,
        checked: Option<bool>,
        depth: u8,
        spans: Vec<FfiInlineSpan>,
    },
    BlockQuote {
        spans: Vec<FfiInlineSpan>,
    },
    Table {
        alignments: Vec<FfiTableAlignment>,
        headers: Vec<FfiTableCell>,
        rows: Vec<FfiTableRow>,
    },
    HorizontalRule,
    MathBlock {
        tex: String,
        math_ml: String,
        unicode_fallback: Option<String>,
        content_hash: String,
    },
    Media {
        url: String,
        alt: String,
        media_kind: String,
        content_hash: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiDiffLineKind {
    Meta,
    HunkHeader,
    Context,
    Added,
    Removed,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiInlineDiffSpan {
    pub start: u32,
    pub end: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDiffLine {
    pub kind: FfiDiffLineKind,
    pub old_line: Option<u32>,
    pub new_line: Option<u32>,
    pub content: String,
    #[uniffi(default = [])]
    pub tokens: Vec<FfiHighlightedToken>,
    #[uniffi(default = [])]
    pub inline_changes: Vec<FfiInlineDiffSpan>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDiffFile {
    pub path: String,
    pub additions: u32,
    pub deletions: u32,
    pub lines: Vec<FfiDiffLine>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiToolStatus {
    Running,
    Completed,
    Failed,
    Denied,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum FfiToolCallDetail {
    Shell {
        command: String,
        cwd: Option<String>,
        exit_code: Option<i32>,
        output_preview: Option<String>,
    },
    FileRead {
        path: String,
        start_line: Option<u32>,
        end_line: Option<u32>,
    },
    FileEdit {
        path: String,
        unified_diff: Option<String>,
    },
    Search {
        query: String,
        scope: Option<String>,
    },
    Subagent {
        child_agent_id: Option<String>,
        role: String,
        prompt_preview: String,
    },
    Generic {
        tool_name: String,
        arguments_json: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiToolStepKind {
    FileRead,
    FileCreate,
    FileEdit,
    Search,
    Shell,
    Subagent,
    Generic,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiToolIconKind {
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
    Generic,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiToolStepDescriptor {
    pub kind: FfiToolStepKind,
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
    pub icon_kind: FfiToolIconKind,
    #[uniffi(default = "")]
    pub verb_key: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiQuestionItem {
    pub id: String,
    pub header: Option<String>,
    pub question: String,
    pub options: Vec<String>,
    pub is_multi_select: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAgentMessageKind {
    DirectMessage,
    FinishNotification,
    Heartbeat,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAgentMessageDeliveryStatus {
    Queued,
    Dispatched,
    Settled,
    Dropped,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPermissionCheckpointRef {
    pub child_agent_id: String,
    pub child_host_id: Option<String>,
    pub permission_request_id: String,
    pub title: String,
    pub allowed_decisions: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAgentMessageVisibility {
    Hidden,
    DirectPromptBubble,
    InlineCard,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiRetryNotice {
    pub attempt: u32,
    pub max_attempts: Option<u32>,
    pub merged_count: u32,
    pub recovered: bool,
    pub summary: String,
    pub detail: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiGuardianRiskLevel {
    Low,
    Medium,
    High,
    Critical,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiGuardianDecision {
    AutoAllow,
    RequireHuman,
    AutoDeny,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiGuardianAssessment {
    pub risk_level: FfiGuardianRiskLevel,
    pub decision: FfiGuardianDecision,
    pub confidence: f32,
    pub classifier_tier: String,
    pub reason: String,
    pub signals: Vec<String>,
    pub latency_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPlanApprovalPayload {
    pub plan_markdown: String,
    pub plan_title: Option<String>,
    pub plan_file_path: Option<String>,
    pub summary: Option<String>,
    pub plan_file_backed: bool,
    pub allowed_prompts: Vec<String>,
    pub source: Option<String>,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum FfiTimelineItem {
    UserPrompt {
        seq: u64,
        message_id: String,
        text: String,
        display_text: String,
        slash_directive: Option<String>,
        badges: Vec<FfiPromptBadge>,
        inferred_badges: Vec<FfiPromptBadge>,
        blocks: Vec<FfiRichBlock>,
        timestamp_ms: Option<i64>,
    },
    AssistantThinking {
        seq: u64,
        item_id: String,
        text: String,
        headline: String,
        timestamp_ms: Option<i64>,
    },
    AssistantMessage {
        seq: u64,
        item_id: String,
        text: String,
        streaming: bool,
        blocks: Vec<FfiRichBlock>,
        timestamp_ms: Option<i64>,
    },
    ToolCall {
        seq: u64,
        call_id: String,
        status: FfiToolStatus,
        summary_title: String,
        preview_body: Option<String>,
        detail: FfiToolCallDetail,
        step_descriptor: Option<FfiToolStepDescriptor>,
        diff_files: Vec<FfiDiffFile>,
        timestamp_ms: Option<i64>,
    },
    PermissionRequest {
        seq: u64,
        request_id: String,
        title: String,
        command_or_path: String,
        detail: FfiToolCallDetail,
        allowed_decisions: Vec<String>,
        resolved_decision: Option<String>,
        guardian_assessment: Option<FfiGuardianAssessment>,
        plan_approval: Option<FfiPlanApprovalPayload>,
        diff_files: Vec<FfiDiffFile>,
        timestamp_ms: Option<i64>,
    },
    QuestionRequest {
        seq: u64,
        request_id: String,
        questions: Vec<FfiQuestionItem>,
        resolved_answers: Option<Vec<Vec<String>>>,
        timestamp_ms: Option<i64>,
    },
    Notice {
        seq: u64,
        level: String,
        message: String,
        retry: Option<FfiRetryNotice>,
        timestamp_ms: Option<i64>,
    },
    AgentMessage {
        seq: u64,
        message_id: String,
        kind: FfiAgentMessageKind,
        source_agent_id: Option<String>,
        source_host_id: Option<String>,
        source_title: Option<String>,
        event: Option<String>,
        display_source_agent_id: Option<String>,
        display_source_host_id: Option<String>,
        display_source_title: Option<String>,
        display_event: Option<String>,
        text: String,
        permission_context: Option<FfiPermissionCheckpointRef>,
        delivery_status: Option<FfiAgentMessageDeliveryStatus>,
        delivery_turn_id: Option<String>,
        blocking_turn_id: Option<String>,
        queued_at_ms: Option<i64>,
        dispatched_at_ms: Option<i64>,
        settled_at_ms: Option<i64>,
        visibility: FfiAgentMessageVisibility,
        clean_text: Option<String>,
        blocks: Vec<FfiRichBlock>,
        timestamp_ms: Option<i64>,
    },
}

fn tool_preview_text(detail: &ToolCallDetail) -> Option<String> {
    match detail {
        ToolCallDetail::Shell { output_preview, .. } => output_preview.clone(),
        ToolCallDetail::FileRead {
            start_line: Some(s),
            end_line: Some(e),
            ..
        } => Some(format!("Lines {s}–{e}")),
        ToolCallDetail::Subagent { prompt_preview, .. } => Some(prompt_preview.clone()),
        ToolCallDetail::Generic { arguments_json, .. } => Some(arguments_json.clone()),
        _ => None,
    }
}

fn tool_primary_target(detail: &ToolCallDetail) -> String {
    match detail {
        ToolCallDetail::Shell { command, .. } => command.clone(),
        ToolCallDetail::FileRead { path, .. } | ToolCallDetail::FileEdit { path, .. } => {
            path.clone()
        }
        ToolCallDetail::Search { query, .. } => query.clone(),
        ToolCallDetail::Subagent { role, .. } => role.clone(),
        ToolCallDetail::Generic {
            tool_name,
            arguments_json,
        } => format!("{tool_name}({arguments_json})"),
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAgentTimeline {
    pub revision: u64,
    pub host_id: String,
    pub agent: Option<FfiAgentCard>,
    pub items: Vec<FfiTimelineItem>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAgentTimelineDelta {
    pub revision: u64,
    pub host_id: String,
    pub agent: Option<FfiAgentCard>,
    pub latest_seq: u64,
    pub upserted_items: Vec<FfiTimelineItem>,
    pub resolved_permissions: HashMap<String, String>,
    pub resolved_questions: HashMap<String, Vec<Vec<String>>>,
}
