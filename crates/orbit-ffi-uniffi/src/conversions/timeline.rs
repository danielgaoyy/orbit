use orbit_client_core::app_core::{AgentTimelineDeltaView, AgentTimelineView, TimelineItemView};
use orbit_client_core::render::{
    DiffFileView, DiffLineKind, DiffLineView, HighlightedLineView, HighlightedTokenView,
    InlineDiffSpan, InlineSpanView, RichBlockView, TableAlignmentView, TableCellView, TableRowView,
};
use orbit_client_core::stage::{
    AgentMessageVisibility, ToolIconKind, ToolStepDescriptorView, ToolStepKind,
    describe_tool_detail, extract_thinking_headline,
};
use orbit_protocol::{
    AgentMessageDeliveryStatus, AgentMessageKind, GuardianAssessment, GuardianDecision,
    GuardianRiskLevel, PermissionCheckpointRef, PlanApprovalPayload, PromptBadge, QuestionItem,
    RetryNoticeView, ToolCallDetail, ToolCallStatus,
};

use super::ffi_vec;
use crate::*;

ffi_bi_struct!(PromptBadge <=> FfiPromptBadge { kind, label, path });
ffi_from_struct!(InlineSpanView => FfiInlineSpan {
    text, bold, italic, strikethrough, inline_code, link_url, math_ml, math_unicode, math_complex
});
ffi_from_struct!(HighlightedTokenView => FfiHighlightedToken |v| {
    text,
    fg_hex: v.fg_hex.to_string(),
    bold,
    italic,
    light_fg_hex: (!v.light_fg_hex.is_empty()).then(|| v.light_fg_hex.to_string()),
    fg_rgb: v.fg_hex.to_packed_rgb_u32(),
    light_fg_rgb: v.light_fg_hex.to_packed_rgb_u32(),
});
ffi_from_struct!(FfiHighlightedToken => HighlightedTokenView |v| {
    text,
    fg_hex: if v.fg_rgb != 0 {
        orbit_client_core::render::HexColor::from_packed_rgb_u32(v.fg_rgb)
    } else {
        v.fg_hex.into()
    },
    light_fg_hex: if v.light_fg_rgb != 0 {
        orbit_client_core::render::HexColor::from_packed_rgb_u32(v.light_fg_rgb)
    } else {
        v.light_fg_hex.map(Into::into).unwrap_or_default()
    },
    bold,
    italic
});
ffi_from_struct!(HighlightedLineView => FfiHighlightedLine { line_number, vec tokens });
ffi_from_enum!(TableAlignmentView => FfiTableAlignment { None, Left, Center, Right });
ffi_from_struct!(TableCellView => FfiTableCell { vec spans });
ffi_from_struct!(TableRowView => FfiTableRow { vec cells });
impl From<RichBlockView> for FfiRichBlock {
    fn from(v: RichBlockView) -> Self {
        match v {
            RichBlockView::Heading { level, spans, .. } => Self::Heading {
                level,
                spans: ffi_vec(spans),
            },
            RichBlockView::Paragraph { spans, .. } => Self::Paragraph {
                spans: ffi_vec(spans),
            },
            RichBlockView::CodeBlock {
                language,
                raw_code,
                lines,
                diagram_kind,
                content_hash,
            } => {
                let ffi_lines = match std::sync::Arc::try_unwrap(lines) {
                    Ok(owned) => ffi_vec(owned),
                    Err(shared) => shared.iter().cloned().map(Into::into).collect(),
                };
                Self::CodeBlock {
                    language,
                    raw_code,
                    lines: ffi_lines,
                    diagram_kind,
                    content_hash,
                }
            }
            RichBlockView::ListItem {
                ordered,
                index,
                checked,
                depth,
                spans,
                ..
            } => Self::ListItem {
                ordered,
                index,
                checked,
                depth,
                spans: ffi_vec(spans),
            },
            RichBlockView::BlockQuote { spans, .. } => Self::BlockQuote {
                spans: ffi_vec(spans),
            },
            RichBlockView::Table {
                alignments,
                headers,
                rows,
                ..
            } => Self::Table {
                alignments: ffi_vec(alignments),
                headers: ffi_vec(headers),
                rows: ffi_vec(rows),
            },
            RichBlockView::MathBlock {
                tex,
                math_ml,
                unicode_fallback,
                content_hash,
            } => Self::MathBlock {
                tex,
                math_ml,
                unicode_fallback,
                content_hash,
            },
            RichBlockView::Media {
                url,
                alt,
                media_kind,
                content_hash,
            } => Self::Media {
                url,
                alt,
                media_kind,
                content_hash,
            },
            RichBlockView::HorizontalRule => Self::HorizontalRule,
        }
    }
}
ffi_bi_enum!(DiffLineKind <=> FfiDiffLineKind { Meta, HunkHeader, Context, Added, Removed });
ffi_from_struct!(InlineDiffSpan => FfiInlineDiffSpan { start as u32, end as u32 });
ffi_from_struct!(FfiInlineDiffSpan => InlineDiffSpan { start as usize, end as usize });
ffi_bi_struct!(DiffLineView <=> FfiDiffLine {
    kind, old_line, new_line, content, vec tokens, vec inline_changes
});
impl From<DiffFileView> for FfiDiffFile {
    fn from(v: DiffFileView) -> Self {
        let lines = match std::sync::Arc::try_unwrap(v.lines) {
            Ok(owned) => ffi_vec(owned),
            Err(shared) => shared.iter().cloned().map(Into::into).collect(),
        };
        Self {
            path: v.path,
            additions: v.additions,
            deletions: v.deletions,
            lines,
        }
    }
}
impl From<FfiDiffFile> for DiffFileView {
    fn from(v: FfiDiffFile) -> Self {
        Self {
            path: v.path,
            additions: v.additions,
            deletions: v.deletions,
            lines: std::sync::Arc::new(ffi_vec(v.lines)),
        }
    }
}
ffi_bi_enum!(ToolCallStatus <=> FfiToolStatus { Running, Completed, Failed, Denied });
impl From<ToolCallDetail> for FfiToolCallDetail {
    fn from(v: ToolCallDetail) -> Self {
        match v {
            ToolCallDetail::Shell {
                command,
                cwd,
                exit_code,
                output_preview,
            } => Self::Shell {
                command,
                cwd,
                exit_code,
                output_preview,
            },
            ToolCallDetail::FileRead {
                path,
                start_line,
                end_line,
            } => Self::FileRead {
                path,
                start_line,
                end_line,
            },
            ToolCallDetail::FileEdit { path, unified_diff } => {
                Self::FileEdit { path, unified_diff }
            }
            ToolCallDetail::Search { query, scope } => Self::Search { query, scope },
            ToolCallDetail::Subagent {
                child_agent_id,
                role,
                prompt_preview,
                error_preview,
                ..
            } => Self::Subagent {
                child_agent_id,
                role,
                prompt_preview: if !prompt_preview.trim().is_empty() {
                    prompt_preview
                } else {
                    error_preview.unwrap_or_default()
                },
            },
            ToolCallDetail::Generic {
                tool_name,
                arguments_json,
            } => Self::Generic {
                tool_name,
                arguments_json,
            },
        }
    }
}

impl From<FfiToolCallDetail> for ToolCallDetail {
    fn from(v: FfiToolCallDetail) -> Self {
        match v {
            FfiToolCallDetail::Shell {
                command,
                cwd,
                exit_code,
                output_preview,
            } => Self::Shell {
                command,
                cwd,
                exit_code,
                output_preview,
            },
            FfiToolCallDetail::FileRead {
                path,
                start_line,
                end_line,
            } => Self::FileRead {
                path,
                start_line,
                end_line,
            },
            FfiToolCallDetail::FileEdit { path, unified_diff } => {
                Self::FileEdit { path, unified_diff }
            }
            FfiToolCallDetail::Search { query, scope } => Self::Search { query, scope },
            FfiToolCallDetail::Subagent {
                child_agent_id,
                role,
                prompt_preview,
            } => Self::Subagent {
                child_agent_id,
                role,
                prompt_preview,
                provider: None,
                model: None,
                error_preview: None,
            },
            FfiToolCallDetail::Generic {
                tool_name,
                arguments_json,
            } => Self::Generic {
                tool_name,
                arguments_json,
            },
        }
    }
}
ffi_from_enum!(ToolStepKind => FfiToolStepKind {
    FileRead, FileCreate, FileEdit, Search, Shell, Subagent, Generic
});
ffi_from_enum!(ToolIconKind => FfiToolIconKind {
    Shell, FileRead, FileCreate, FileEdit, SearchText, SearchFiles, Web, Subagent,
    Timer, Message, Plan, Mcp, Generic
});
ffi_from_struct!(ToolStepDescriptorView => FfiToolStepDescriptor {
    kind, verb, target, secondary_meta, open_path, additions, deletions, exit_code,
    is_running, is_failed, is_denied, has_expandable_detail, icon_kind, verb_key
});
ffi_from_struct!(QuestionItem => FfiQuestionItem { id, header, question, options, is_multi_select });
ffi_from_enum!(AgentMessageKind => FfiAgentMessageKind {
    DirectMessage, FinishNotification, Heartbeat
});
ffi_from_enum!(AgentMessageDeliveryStatus => FfiAgentMessageDeliveryStatus {
    Queued, Dispatched, Settled, Dropped
});
ffi_from_struct!(PermissionCheckpointRef => FfiPermissionCheckpointRef |v| {
    child_agent_id: v.agent_id,
    child_host_id: v.host_id,
    permission_request_id: v.request_id,
    title, allowed_decisions
});
ffi_from_enum!(AgentMessageVisibility => FfiAgentMessageVisibility {
    Hidden, DirectPromptBubble, InlineCard
});
ffi_from_struct!(RetryNoticeView => FfiRetryNotice {
    attempt, max_attempts, merged_count, recovered, summary, detail
});
ffi_from_enum!(GuardianRiskLevel => FfiGuardianRiskLevel { Low, Medium, High, Critical });
ffi_from_enum!(GuardianDecision => FfiGuardianDecision { AutoAllow, RequireHuman, AutoDeny });
ffi_from_struct!(GuardianAssessment => FfiGuardianAssessment {
    risk_level, decision, confidence, classifier_tier, reason, signals, latency_ms
});
ffi_from_struct!(PlanApprovalPayload => FfiPlanApprovalPayload {
    plan_markdown, plan_title, plan_file_path, summary, plan_file_backed, allowed_prompts, source
});

impl From<TimelineItemView> for FfiTimelineItem {
    fn from(v: TimelineItemView) -> Self {
        match v {
            TimelineItemView::UserPrompt {
                seq,
                message_id,
                text,
                display_text,
                slash_directive,
                badges,
                inferred_badges,
                blocks,
                timestamp_ms,
                ..
            } => Self::UserPrompt {
                seq,
                message_id,
                text,
                display_text,
                slash_directive,
                badges: ffi_vec(badges),
                inferred_badges: ffi_vec(inferred_badges),
                blocks: ffi_vec(blocks),
                timestamp_ms,
            },
            TimelineItemView::AssistantThinking {
                seq,
                item_id,
                text,
                timestamp_ms,
                ..
            } => Self::AssistantThinking {
                seq,
                item_id,
                headline: extract_thinking_headline(&text, true),
                text,
                timestamp_ms,
            },
            TimelineItemView::AssistantMessage {
                seq,
                item_id,
                text,
                streaming,
                blocks,
                timestamp_ms,
                ..
            } => Self::AssistantMessage {
                seq,
                item_id,
                text,
                streaming,
                blocks: ffi_vec(blocks),
                timestamp_ms,
            },
            TimelineItemView::ToolCall {
                seq,
                call_id,
                status,
                summary_title,
                detail,
                step_descriptor,
                diff_files,
                timestamp_ms,
                ..
            } => {
                let resolved_desc = step_descriptor
                    .or_else(|| {
                        Some(describe_tool_detail(
                            status,
                            &summary_title,
                            &detail,
                            &diff_files,
                            None,
                        ))
                    })
                    .map(Into::into);
                let preview_body = tool_preview_text(&detail);
                Self::ToolCall {
                    seq,
                    call_id,
                    status: status.into(),
                    summary_title,
                    preview_body,
                    detail: detail.into(),
                    step_descriptor: resolved_desc,
                    diff_files: ffi_vec(diff_files),
                    timestamp_ms,
                }
            }
            TimelineItemView::PermissionRequest {
                seq,
                request_id,
                title,
                detail,
                allowed_decisions,
                resolved_decision,
                guardian_assessment,
                plan_approval,
                diff_files,
                timestamp_ms,
                ..
            } => Self::PermissionRequest {
                seq,
                request_id,
                title,
                command_or_path: tool_primary_target(&detail),
                detail: detail.into(),
                allowed_decisions,
                resolved_decision,
                guardian_assessment: guardian_assessment.map(Into::into),
                plan_approval: plan_approval.map(Into::into),
                diff_files: ffi_vec(diff_files),
                timestamp_ms,
            },
            TimelineItemView::QuestionRequest {
                seq,
                request_id,
                questions,
                resolved_answers,
                timestamp_ms,
                ..
            } => Self::QuestionRequest {
                seq,
                request_id,
                questions: ffi_vec(questions),
                resolved_answers,
                timestamp_ms,
            },
            TimelineItemView::Notice {
                seq,
                level,
                message,
                retry,
                timestamp_ms,
                ..
            } => Self::Notice {
                seq,
                level,
                message,
                retry: retry.map(Into::into),
                timestamp_ms,
            },
            TimelineItemView::AgentMessage {
                seq,
                message_id,
                kind,
                source_agent_id,
                source_host_id,
                source_title,
                event,
                display_source_agent_id,
                display_source_host_id,
                display_source_title,
                display_event,
                text,
                permission_context,
                delivery_status,
                delivery_turn_id,
                blocking_turn_id,
                queued_at_ms,
                dispatched_at_ms,
                settled_at_ms,
                visibility,
                clean_text,
                blocks,
                timestamp_ms,
                ..
            } => Self::AgentMessage {
                seq,
                message_id,
                kind: kind.into(),
                source_agent_id,
                source_host_id,
                source_title,
                event,
                display_source_agent_id,
                display_source_host_id,
                display_source_title,
                display_event,
                text,
                permission_context: permission_context.map(Into::into),
                delivery_status: delivery_status.map(Into::into),
                delivery_turn_id,
                blocking_turn_id,
                queued_at_ms,
                dispatched_at_ms,
                settled_at_ms,
                visibility: visibility.into(),
                clean_text,
                blocks: ffi_vec(blocks),
                timestamp_ms,
            },
        }
    }
}

ffi_from_struct!(AgentTimelineView => FfiAgentTimeline { revision, host_id, opt agent, vec items });
ffi_from_struct!(AgentTimelineDeltaView => FfiAgentTimelineDelta {
    revision, host_id, opt agent, latest_seq, vec upserted_items,
    resolved_permissions, resolved_questions
});
