use orbit_client_core::app_core::{
    GitReviewView, RewindAgentResultView, SideQuestionStreamEvent, StagedAttachmentView,
    WorkspaceFileView,
};
use orbit_client_core::contract::{
    ForkAgentResultView, RenderDiagramRequest, RenderDiagramView, WorkspaceEntryMutationResultView,
    WorkspaceFileWriteResultView,
};
use orbit_client_core::diagram::{DiagramKind, DiagramTheme};
use orbit_client_core::render::{TerminalRowView, TerminalScreenView, TerminalSpanView};
use orbit_protocol::{
    HandoffFileChange, WorkspaceFileConflict, WorktreeHandoffDirection, WorktreeHandoffMode,
    WorktreeHandoffOutcome, WorktreeHandoffPreview,
};

use crate::*;

impl From<RewindAgentResultView> for FfiRewindAgentResult {
    fn from(v: RewindAgentResultView) -> Self {
        Self {
            agent: v.agent.into(),
            restored_files: v.restored_files,
            restored_prompt: v.restored_prompt,
            notice: v.notice,
        }
    }
}

impl From<ForkAgentResultView> for FfiForkAgentResult {
    fn from(v: ForkAgentResultView) -> Self {
        Self {
            agent: v.agent.into(),
            workspace: v.workspace.map(Into::into),
        }
    }
}

impl From<FfiWorktreeHandoffDirection> for WorktreeHandoffDirection {
    fn from(v: FfiWorktreeHandoffDirection) -> Self {
        match v {
            FfiWorktreeHandoffDirection::WorktreeToLocal => Self::WorktreeToLocal,
            FfiWorktreeHandoffDirection::LocalToWorktree => Self::LocalToWorktree,
        }
    }
}

impl From<WorktreeHandoffDirection> for FfiWorktreeHandoffDirection {
    fn from(v: WorktreeHandoffDirection) -> Self {
        match v {
            WorktreeHandoffDirection::WorktreeToLocal => Self::WorktreeToLocal,
            WorktreeHandoffDirection::LocalToWorktree => Self::LocalToWorktree,
        }
    }
}

impl From<FfiWorktreeHandoffMode> for WorktreeHandoffMode {
    fn from(v: FfiWorktreeHandoffMode) -> Self {
        match v {
            FfiWorktreeHandoffMode::Apply => Self::Apply,
            FfiWorktreeHandoffMode::Move => Self::Move,
        }
    }
}

impl From<WorktreeHandoffMode> for FfiWorktreeHandoffMode {
    fn from(v: WorktreeHandoffMode) -> Self {
        match v {
            WorktreeHandoffMode::Apply => Self::Apply,
            WorktreeHandoffMode::Move => Self::Move,
        }
    }
}

impl From<HandoffFileChange> for FfiHandoffFileChange {
    fn from(v: HandoffFileChange) -> Self {
        Self {
            path: v.path,
            status: v.status,
            insertions: v.insertions,
            deletions: v.deletions,
            is_untracked: v.is_untracked,
            has_conflict: v.has_conflict,
        }
    }
}

impl From<WorktreeHandoffPreview> for FfiWorktreeHandoffPreview {
    fn from(v: WorktreeHandoffPreview) -> Self {
        Self {
            direction: v.direction.into(),
            source_cwd: v.source_cwd,
            target_cwd: v.target_cwd,
            source_branch: v.source_branch,
            target_branch: v.target_branch,
            commit_count: v.commit_count,
            files: v.files.into_iter().map(Into::into).collect(),
            total_insertions: v.total_insertions,
            total_deletions: v.total_deletions,
            target_dirty: v.target_dirty,
            conflicts: v.conflicts,
            can_apply_cleanly: v.can_apply_cleanly,
            warning: v.warning,
        }
    }
}

impl From<WorktreeHandoffOutcome> for FfiWorktreeHandoffOutcome {
    fn from(v: WorktreeHandoffOutcome) -> Self {
        Self {
            direction: v.direction.into(),
            mode: v.mode.into(),
            applied_files: v.applied_files,
            backup_ref: v.backup_ref,
            target_workspace: v.target_workspace.map(Into::into),
            target_cwd: v.target_cwd,
            had_conflicts: v.had_conflicts,
            conflict_files: v.conflict_files,
            summary: v.summary,
        }
    }
}

impl From<WorkspaceFileView> for FfiWorkspaceFile {
    fn from(v: WorkspaceFileView) -> Self {
        Self {
            host_id: v.host_id,
            cwd: v.cwd,
            path: v.path,
            resolved_path: v.resolved_path,
            language: v.language,
            content_kind: v.content_kind,
            mime_type: v.mime_type,
            content: v.content,
            size_bytes: v.size_bytes,
            truncated: v.truncated,
            etag: v.etag,
            mtime_unix_ms: v.mtime_unix_ms,
            writable: v.writable,
            line_ending: v.line_ending,
            highlighted_lines: v.highlighted_lines.into_iter().map(Into::into).collect(),
            markdown_blocks: v.markdown_blocks.into_iter().map(Into::into).collect(),
            offset_bytes: v.offset_bytes,
            next_offset_bytes: v.next_offset_bytes,
            etag_mismatch: v.etag_mismatch,
            highlight_truncated: v.highlight_truncated,
        }
    }
}

impl From<WorkspaceFileConflict> for FfiWorkspaceFileConflict {
    fn from(v: WorkspaceFileConflict) -> Self {
        Self {
            current_etag: v.current_etag,
            current_content: v.current_content,
            current_size_bytes: v.current_size_bytes,
            current_mtime_unix_ms: v.current_mtime_unix_ms,
        }
    }
}

impl From<WorkspaceFileWriteResultView> for FfiWorkspaceFileWriteResult {
    fn from(v: WorkspaceFileWriteResultView) -> Self {
        Self {
            host_id: v.host_id,
            cwd: v.cwd,
            path: v.path,
            etag: v.etag,
            size_bytes: v.size_bytes,
            mtime_unix_ms: v.mtime_unix_ms,
            conflict: v.conflict.map(Into::into),
        }
    }
}

impl From<WorkspaceEntryMutationResultView> for FfiWorkspaceEntryMutationResult {
    fn from(v: WorkspaceEntryMutationResultView) -> Self {
        Self {
            host_id: v.host_id,
            cwd: v.cwd,
            path: v.path,
            new_path: v.new_path,
            action: v.action,
        }
    }
}

impl From<DiagramKind> for FfiDiagramKind {
    fn from(v: DiagramKind) -> Self {
        match v {
            DiagramKind::Mermaid => Self::Mermaid,
            DiagramKind::Svg => Self::Svg,
            DiagramKind::Graphviz => Self::Graphviz,
        }
    }
}

impl From<FfiDiagramKind> for DiagramKind {
    fn from(v: FfiDiagramKind) -> Self {
        match v {
            FfiDiagramKind::Mermaid => Self::Mermaid,
            FfiDiagramKind::Svg => Self::Svg,
            FfiDiagramKind::Graphviz => Self::Graphviz,
        }
    }
}

impl From<DiagramTheme> for FfiDiagramTheme {
    fn from(v: DiagramTheme) -> Self {
        match v {
            DiagramTheme::Light => Self::Light,
            DiagramTheme::Dark => Self::Dark,
        }
    }
}

impl From<FfiDiagramTheme> for DiagramTheme {
    fn from(v: FfiDiagramTheme) -> Self {
        match v {
            FfiDiagramTheme::Light => Self::Light,
            FfiDiagramTheme::Dark => Self::Dark,
        }
    }
}

impl From<FfiRenderDiagramRequest> for RenderDiagramRequest {
    fn from(v: FfiRenderDiagramRequest) -> Self {
        Self {
            kind: v.kind.into(),
            source: v.source,
            theme: v.theme.into(),
        }
    }
}

impl From<RenderDiagramView> for FfiRenderDiagramView {
    fn from(v: RenderDiagramView) -> Self {
        Self {
            kind: v.kind.into(),
            theme: v.theme.into(),
            svg: v.svg,
            width: v.width,
            height: v.height,
            error: v.error,
            diagram_type_label: v.diagram_type_label,
        }
    }
}

impl From<SideQuestionStreamEvent> for FfiSideQuestionEvent {
    fn from(v: SideQuestionStreamEvent) -> Self {
        match v {
            SideQuestionStreamEvent::Delta {
                request_id,
                text_delta,
            } => Self::Delta {
                request_id,
                text_delta,
            },
            SideQuestionStreamEvent::Done {
                request_id,
                full_text,
                error,
                cancelled,
                ..
            } => Self::Done {
                request_id,
                full_text,
                error,
                cancelled,
            },
            other => {
                let request_id = match &other {
                    SideQuestionStreamEvent::SessionMeta { request_id, .. }
                    | SideQuestionStreamEvent::ThinkingDelta { request_id, .. }
                    | SideQuestionStreamEvent::StepStarted { request_id, .. }
                    | SideQuestionStreamEvent::StepUpdated { request_id, .. }
                    | SideQuestionStreamEvent::WriteBlocked { request_id, .. }
                    | SideQuestionStreamEvent::Blocks { request_id, .. } => request_id.clone(),
                    SideQuestionStreamEvent::Delta { request_id, .. }
                    | SideQuestionStreamEvent::Done { request_id, .. } => request_id.clone(),
                };
                let event_json = serde_json::to_string(&other).unwrap_or_else(|_| "{}".to_string());
                Self::Rich {
                    request_id,
                    event_json,
                }
            }
        }
    }
}

impl From<GitReviewView> for FfiGitReview {
    fn from(v: GitReviewView) -> Self {
        let (is_git_repo, branch, upstream, ahead, behind, changed_files) = match v.status {
            Some(s) => (
                s.is_git_repo,
                s.branch,
                s.upstream,
                s.ahead,
                s.behind,
                s.files
                    .into_iter()
                    .map(|f| FfiGitFileEntry {
                        path: f.path,
                        status: f.status,
                        staged: f.staged,
                        untracked: f.untracked,
                    })
                    .collect(),
            ),
            None => (false, None, None, 0, 0, Vec::new()),
        };
        Self {
            revision: v.revision,
            host_id: v.host_id,
            cwd: v.cwd,
            is_git_repo,
            branch,
            upstream,
            ahead,
            behind,
            selected_path: v.selected_path,
            status_reverify_pending: v.status_reverify_pending,
            raw_diff: v.raw_diff,
            changed_files,
            diff_files: v.diff_files.into_iter().map(Into::into).collect(),
            staged: v.staged,
            diff_revision: v.diff_revision,
            diff_in_flight: v.diff_in_flight,
            status_revision: v.status_revision,
            status_identity_epoch: v.status_identity_epoch,
            cwd_identity_epoch: v.cwd_identity_epoch,
            last_diff_error_revision: v.last_diff_error_revision,
            last_diff_error_status_revision: v.last_diff_error_status_revision,
        }
    }
}

impl From<TerminalSpanView> for FfiTerminalSpan {
    fn from(s: TerminalSpanView) -> Self {
        Self {
            text: s.text,
            fg_hex: s.fg_hex,
            bg_hex: s.bg_hex,
            bold: s.bold,
            underline: s.underline,
            inverse: s.inverse,
        }
    }
}

impl From<TerminalRowView> for FfiTerminalRow {
    fn from(r: TerminalRowView) -> Self {
        Self {
            row_index: r.row_index,
            spans: r.spans.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<TerminalScreenView> for FfiTerminalScreen {
    fn from(v: TerminalScreenView) -> Self {
        Self {
            cols: v.cols,
            rows: v.rows,
            cursor_row: v.cursor_row,
            cursor_col: v.cursor_col,
            rows_data: v.rows_data.into_iter().map(Into::into).collect(),
            scrollback_lines: v.scrollback_lines,
        }
    }
}

impl From<StagedAttachmentView> for FfiStagedAttachment {
    fn from(v: StagedAttachmentView) -> Self {
        Self {
            path: v.path,
            filename: v.filename,
            size_bytes: v.size_bytes,
        }
    }
}
