use orbit_client_core::app_core::{
    GitReviewView, RewindAgentResultView, SideQuestionStreamEvent, StagedAttachmentView,
    WorkspaceFileView,
};
use orbit_client_core::contract::{
    ForkAgentResultView, MediaUrlView, RenderDiagramRequest, RenderDiagramView,
    WorkspaceEntryMutationResultView, WorkspaceFileWriteResultView,
};
use orbit_client_core::diagram::{DiagramKind, DiagramTheme};
use orbit_client_core::render::{TerminalRowView, TerminalScreenView, TerminalSpanView};
use orbit_protocol::{
    HandoffFileChange, WorkspaceFileConflict, WorktreeHandoffDirection, WorktreeHandoffMode,
    WorktreeHandoffOutcome, WorktreeHandoffPreview,
};

use super::ffi_vec;
use crate::*;

ffi_from_struct!(RewindAgentResultView => FfiRewindAgentResult {
    agent, restored_files, restored_prompt, notice
});
ffi_from_struct!(ForkAgentResultView => FfiForkAgentResult { agent, opt workspace });
ffi_bi_enum!(WorktreeHandoffDirection <=> FfiWorktreeHandoffDirection {
    WorktreeToLocal, LocalToWorktree
});
ffi_bi_enum!(WorktreeHandoffMode <=> FfiWorktreeHandoffMode { Apply, Move });
ffi_from_struct!(HandoffFileChange => FfiHandoffFileChange {
    path, status, insertions, deletions, is_untracked, has_conflict
});
ffi_from_struct!(WorktreeHandoffPreview => FfiWorktreeHandoffPreview {
    direction, source_cwd, target_cwd, source_branch, target_branch, commit_count, vec files,
    total_insertions, total_deletions, target_dirty, conflicts, can_apply_cleanly, warning
});
ffi_from_struct!(WorktreeHandoffOutcome => FfiWorktreeHandoffOutcome {
    direction, mode, applied_files, backup_ref, opt target_workspace, target_cwd,
    had_conflicts, conflict_files, summary
});
ffi_from_struct!(WorkspaceFileView => FfiWorkspaceFile {
    host_id, cwd, path, resolved_path, language, content_kind, mime_type, content, size_bytes,
    truncated, etag, mtime_unix_ms, writable, line_ending, vec highlighted_lines,
    vec markdown_blocks, offset_bytes, next_offset_bytes, etag_mismatch, highlight_truncated
});
ffi_from_struct!(MediaUrlView => FfiMediaUrl { url, modality, mime_type, filename });
ffi_from_struct!(WorkspaceFileConflict => FfiWorkspaceFileConflict {
    current_etag, current_content, current_size_bytes, current_mtime_unix_ms
});
ffi_from_struct!(WorkspaceFileWriteResultView => FfiWorkspaceFileWriteResult {
    host_id, cwd, path, etag, size_bytes, mtime_unix_ms, opt conflict
});
ffi_from_struct!(WorkspaceEntryMutationResultView => FfiWorkspaceEntryMutationResult {
    host_id, cwd, path, new_path, action
});
ffi_bi_enum!(DiagramKind <=> FfiDiagramKind { Mermaid, Svg, Graphviz });
ffi_bi_enum!(DiagramTheme <=> FfiDiagramTheme { Light, Dark });
ffi_from_struct!(FfiRenderDiagramRequest => RenderDiagramRequest { kind, source, theme });
ffi_from_struct!(RenderDiagramView => FfiRenderDiagramView {
    kind, theme, svg, width, height, error, diagram_type_label
});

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
                    | SideQuestionStreamEvent::Blocks { request_id, .. }
                    | SideQuestionStreamEvent::Delta { request_id, .. }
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
            diff_files: ffi_vec(v.diff_files),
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

ffi_from_struct!(TerminalSpanView => FfiTerminalSpan {
    text, fg_hex, bg_hex, bold, underline, inverse
});
ffi_from_struct!(TerminalRowView => FfiTerminalRow { row_index, vec spans });
ffi_from_struct!(TerminalScreenView => FfiTerminalScreen {
    cols, rows, cursor_row, cursor_col, vec rows_data, scrollback_lines
});
ffi_from_struct!(StagedAttachmentView => FfiStagedAttachment { path, filename, size_bytes });
