// --- Wave 4: Workbench (Git / Board / Cron) & Math Records ---

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiGitBranchValidation {
    pub valid: bool,
    pub normalized: Option<String>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiParsedHunkHeader {
    pub old_start: u32,
    pub old_count: u32,
    pub new_start: u32,
    pub new_count: u32,
    pub section_heading: String,
}

#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct FfiDiffHunkInput {
    #[uniffi(default = None)]
    pub header: Option<String>,
    #[uniffi(default = None)]
    pub old_start: Option<u32>,
    #[uniffi(default = None)]
    pub old_count: Option<u32>,
    #[uniffi(default = None)]
    pub new_start: Option<u32>,
    #[uniffi(default = None)]
    pub new_count: Option<u32>,
    #[uniffi(default = None)]
    pub section_heading: Option<String>,
    pub lines: Vec<FfiDiffLine>,
    #[uniffi(default = false)]
    pub is_new_file: bool,
    #[uniffi(default = false)]
    pub is_deleted_file: bool,
    #[uniffi(default = false)]
    pub truncated: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiIndexedDiffHunk {
    pub hunk_index: u32,
    pub header_line_index: u32,
    pub header: String,
    pub old_start: u32,
    pub old_count: u32,
    pub new_start: u32,
    pub new_count: u32,
    pub section_heading: Option<String>,
    pub lines: Vec<FfiDiffLine>,
    pub is_new_file: bool,
    pub is_deleted_file: bool,
    pub truncated: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBoardSectionKind {
    Decisions,
    Tasks,
    Findings,
    Custom,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiParsedBoardSection {
    pub key: String,
    pub raw_heading: String,
    pub display_title: String,
    pub kind: FfiBoardSectionKind,
    pub markdown: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiParsedWorkspaceBoard {
    pub extracted_goal: Option<String>,
    pub sections: Vec<FfiParsedBoardSection>,
    pub open_task_count: u32,
    pub done_task_count: u32,
    pub is_empty_or_boilerplate: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiCronExprKind {
    Cron5,
    EveryInterval,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiCronValidation {
    pub valid: bool,
    pub normalized: Option<String>,
    pub kind: Option<FfiCronExprKind>,
    pub description: Option<String>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiMathUnicodeFallback {
    pub text: String,
    pub complex: bool,
}
