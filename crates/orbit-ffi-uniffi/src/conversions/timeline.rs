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

use crate::*;

impl From<PromptBadge> for FfiPromptBadge {
    fn from(v: PromptBadge) -> Self {
        Self {
            kind: v.kind,
            label: v.label,
            path: v.path,
        }
    }
}

impl From<FfiPromptBadge> for PromptBadge {
    fn from(v: FfiPromptBadge) -> Self {
        Self {
            kind: v.kind,
            label: v.label,
            path: v.path,
        }
    }
}

impl From<InlineSpanView> for FfiInlineSpan {
    fn from(v: InlineSpanView) -> Self {
        Self {
            text: v.text,
            bold: v.bold,
            italic: v.italic,
            strikethrough: v.strikethrough,
            inline_code: v.inline_code,
            link_url: v.link_url,
            math_ml: v.math_ml,
            math_unicode: v.math_unicode,
            math_complex: v.math_complex,
        }
    }
}

impl From<HighlightedTokenView> for FfiHighlightedToken {
    fn from(v: HighlightedTokenView) -> Self {
        Self {
            text: v.text,
            fg_hex: v.fg_hex,
            bold: v.bold,
            italic: v.italic,
            light_fg_hex: (!v.light_fg_hex.is_empty()).then_some(v.light_fg_hex),
        }
    }
}

impl From<FfiHighlightedToken> for HighlightedTokenView {
    fn from(v: FfiHighlightedToken) -> Self {
        Self {
            text: v.text,
            fg_hex: v.fg_hex,
            light_fg_hex: v.light_fg_hex.unwrap_or_default(),
            bold: v.bold,
            italic: v.italic,
        }
    }
}

impl From<HighlightedLineView> for FfiHighlightedLine {
    fn from(v: HighlightedLineView) -> Self {
        Self {
            line_number: v.line_number,
            tokens: v.tokens.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<TableAlignmentView> for FfiTableAlignment {
    fn from(v: TableAlignmentView) -> Self {
        match v {
            TableAlignmentView::None => Self::None,
            TableAlignmentView::Left => Self::Left,
            TableAlignmentView::Center => Self::Center,
            TableAlignmentView::Right => Self::Right,
        }
    }
}

impl From<TableCellView> for FfiTableCell {
    fn from(v: TableCellView) -> Self {
        Self {
            spans: v.spans.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<TableRowView> for FfiTableRow {
    fn from(v: TableRowView) -> Self {
        Self {
            cells: v.cells.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<RichBlockView> for FfiRichBlock {
    fn from(v: RichBlockView) -> Self {
        match v {
            RichBlockView::Heading { level, spans, .. } => Self::Heading {
                level,
                spans: spans.into_iter().map(Into::into).collect(),
            },
            RichBlockView::Paragraph { spans, .. } => Self::Paragraph {
                spans: spans.into_iter().map(Into::into).collect(),
            },
            RichBlockView::CodeBlock {
                language,
                raw_code,
                lines,
                diagram_kind,
                content_hash,
            } => Self::CodeBlock {
                language,
                raw_code,
                lines: lines.into_iter().map(Into::into).collect(),
                diagram_kind,
                content_hash,
            },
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
                spans: spans.into_iter().map(Into::into).collect(),
            },
            RichBlockView::BlockQuote { spans, .. } => Self::BlockQuote {
                spans: spans.into_iter().map(Into::into).collect(),
            },
            RichBlockView::Table {
                alignments,
                headers,
                rows,
                ..
            } => Self::Table {
                alignments: alignments.into_iter().map(Into::into).collect(),
                headers: headers.into_iter().map(Into::into).collect(),
                rows: rows.into_iter().map(Into::into).collect(),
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
            RichBlockView::HorizontalRule => Self::HorizontalRule,
        }
    }
}

impl From<DiffLineKind> for FfiDiffLineKind {
    fn from(k: DiffLineKind) -> Self {
        match k {
            DiffLineKind::Meta => Self::Meta,
            DiffLineKind::HunkHeader => Self::HunkHeader,
            DiffLineKind::Context => Self::Context,
            DiffLineKind::Added => Self::Added,
            DiffLineKind::Removed => Self::Removed,
        }
    }
}

impl From<FfiDiffLineKind> for DiffLineKind {
    fn from(k: FfiDiffLineKind) -> Self {
        match k {
            FfiDiffLineKind::Meta => Self::Meta,
            FfiDiffLineKind::HunkHeader => Self::HunkHeader,
            FfiDiffLineKind::Context => Self::Context,
            FfiDiffLineKind::Added => Self::Added,
            FfiDiffLineKind::Removed => Self::Removed,
        }
    }
}

impl From<InlineDiffSpan> for FfiInlineDiffSpan {
    fn from(v: InlineDiffSpan) -> Self {
        Self {
            start: v.start as u32,
            end: v.end as u32,
        }
    }
}

impl From<FfiInlineDiffSpan> for InlineDiffSpan {
    fn from(v: FfiInlineDiffSpan) -> Self {
        Self {
            start: v.start as usize,
            end: v.end as usize,
        }
    }
}

impl From<DiffLineView> for FfiDiffLine {
    fn from(v: DiffLineView) -> Self {
        Self {
            kind: v.kind.into(),
            old_line: v.old_line,
            new_line: v.new_line,
            content: v.content,
            tokens: v.tokens.into_iter().map(Into::into).collect(),
            inline_changes: v.inline_changes.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<FfiDiffLine> for DiffLineView {
    fn from(v: FfiDiffLine) -> Self {
        Self {
            kind: v.kind.into(),
            old_line: v.old_line,
            new_line: v.new_line,
            content: v.content,
            tokens: v.tokens.into_iter().map(Into::into).collect(),
            inline_changes: v.inline_changes.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<DiffFileView> for FfiDiffFile {
    fn from(v: DiffFileView) -> Self {
        Self {
            path: v.path,
            additions: v.additions,
            deletions: v.deletions,
            lines: v.lines.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<FfiDiffFile> for DiffFileView {
    fn from(v: FfiDiffFile) -> Self {
        Self {
            path: v.path,
            additions: v.additions,
            deletions: v.deletions,
            lines: v.lines.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<ToolCallStatus> for FfiToolStatus {
    fn from(s: ToolCallStatus) -> Self {
        match s {
            ToolCallStatus::Running => Self::Running,
            ToolCallStatus::Completed => Self::Completed,
            ToolCallStatus::Failed => Self::Failed,
            ToolCallStatus::Denied => Self::Denied,
        }
    }
}

impl From<FfiToolStatus> for ToolCallStatus {
    fn from(s: FfiToolStatus) -> Self {
        match s {
            FfiToolStatus::Running => Self::Running,
            FfiToolStatus::Completed => Self::Completed,
            FfiToolStatus::Failed => Self::Failed,
            FfiToolStatus::Denied => Self::Denied,
        }
    }
}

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
            } => Self::Subagent {
                child_agent_id,
                role,
                prompt_preview,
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

impl From<ToolStepKind> for FfiToolStepKind {
    fn from(v: ToolStepKind) -> Self {
        match v {
            ToolStepKind::FileRead => Self::FileRead,
            ToolStepKind::FileCreate => Self::FileCreate,
            ToolStepKind::FileEdit => Self::FileEdit,
            ToolStepKind::Search => Self::Search,
            ToolStepKind::Shell => Self::Shell,
            ToolStepKind::Subagent => Self::Subagent,
            ToolStepKind::Generic => Self::Generic,
        }
    }
}

impl From<ToolIconKind> for FfiToolIconKind {
    fn from(v: ToolIconKind) -> Self {
        match v {
            ToolIconKind::Shell => Self::Shell,
            ToolIconKind::FileRead => Self::FileRead,
            ToolIconKind::FileCreate => Self::FileCreate,
            ToolIconKind::FileEdit => Self::FileEdit,
            ToolIconKind::SearchText => Self::SearchText,
            ToolIconKind::SearchFiles => Self::SearchFiles,
            ToolIconKind::Web => Self::Web,
            ToolIconKind::Subagent => Self::Subagent,
            ToolIconKind::Timer => Self::Timer,
            ToolIconKind::Message => Self::Message,
            ToolIconKind::Plan => Self::Plan,
            ToolIconKind::Mcp => Self::Mcp,
            ToolIconKind::Generic => Self::Generic,
        }
    }
}

impl From<ToolStepDescriptorView> for FfiToolStepDescriptor {
    fn from(v: ToolStepDescriptorView) -> Self {
        Self {
            kind: v.kind.into(),
            verb: v.verb,
            target: v.target,
            secondary_meta: v.secondary_meta,
            open_path: v.open_path,
            additions: v.additions,
            deletions: v.deletions,
            exit_code: v.exit_code,
            is_running: v.is_running,
            is_failed: v.is_failed,
            is_denied: v.is_denied,
            has_expandable_detail: v.has_expandable_detail,
            icon_kind: v.icon_kind.into(),
        }
    }
}

impl From<QuestionItem> for FfiQuestionItem {
    fn from(q: QuestionItem) -> Self {
        Self {
            id: q.id,
            header: q.header,
            question: q.question,
            options: q.options,
            is_multi_select: q.is_multi_select,
        }
    }
}

impl From<AgentMessageKind> for FfiAgentMessageKind {
    fn from(v: AgentMessageKind) -> Self {
        match v {
            AgentMessageKind::DirectMessage => Self::DirectMessage,
            AgentMessageKind::FinishNotification => Self::FinishNotification,
            AgentMessageKind::Heartbeat => Self::Heartbeat,
        }
    }
}

impl From<AgentMessageDeliveryStatus> for FfiAgentMessageDeliveryStatus {
    fn from(v: AgentMessageDeliveryStatus) -> Self {
        match v {
            AgentMessageDeliveryStatus::Queued => Self::Queued,
            AgentMessageDeliveryStatus::Dispatched => Self::Dispatched,
            AgentMessageDeliveryStatus::Settled => Self::Settled,
            AgentMessageDeliveryStatus::Dropped => Self::Dropped,
        }
    }
}

impl From<PermissionCheckpointRef> for FfiPermissionCheckpointRef {
    fn from(v: PermissionCheckpointRef) -> Self {
        Self {
            child_agent_id: v.agent_id,
            child_host_id: v.host_id,
            permission_request_id: v.request_id,
            title: v.title,
            allowed_decisions: v.allowed_decisions,
        }
    }
}

impl From<AgentMessageVisibility> for FfiAgentMessageVisibility {
    fn from(v: AgentMessageVisibility) -> Self {
        match v {
            AgentMessageVisibility::Hidden => Self::Hidden,
            AgentMessageVisibility::DirectPromptBubble => Self::DirectPromptBubble,
            AgentMessageVisibility::InlineCard => Self::InlineCard,
        }
    }
}

impl From<RetryNoticeView> for FfiRetryNotice {
    fn from(v: RetryNoticeView) -> Self {
        Self {
            attempt: v.attempt,
            max_attempts: v.max_attempts,
            merged_count: v.merged_count,
            recovered: v.recovered,
            summary: v.summary,
            detail: v.detail,
        }
    }
}

impl From<GuardianRiskLevel> for FfiGuardianRiskLevel {
    fn from(v: GuardianRiskLevel) -> Self {
        match v {
            GuardianRiskLevel::Low => Self::Low,
            GuardianRiskLevel::Medium => Self::Medium,
            GuardianRiskLevel::High => Self::High,
            GuardianRiskLevel::Critical => Self::Critical,
        }
    }
}

impl From<GuardianDecision> for FfiGuardianDecision {
    fn from(v: GuardianDecision) -> Self {
        match v {
            GuardianDecision::AutoAllow => Self::AutoAllow,
            GuardianDecision::RequireHuman => Self::RequireHuman,
            GuardianDecision::AutoDeny => Self::AutoDeny,
        }
    }
}

impl From<GuardianAssessment> for FfiGuardianAssessment {
    fn from(v: GuardianAssessment) -> Self {
        Self {
            risk_level: v.risk_level.into(),
            decision: v.decision.into(),
            confidence: v.confidence,
            classifier_tier: v.classifier_tier,
            reason: v.reason,
            signals: v.signals,
            latency_ms: v.latency_ms,
        }
    }
}

impl From<PlanApprovalPayload> for FfiPlanApprovalPayload {
    fn from(v: PlanApprovalPayload) -> Self {
        Self {
            plan_markdown: v.plan_markdown,
            plan_title: v.plan_title,
            plan_file_path: v.plan_file_path,
            summary: v.summary,
            plan_file_backed: v.plan_file_backed,
            allowed_prompts: v.allowed_prompts,
            source: v.source,
        }
    }
}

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
                badges: badges.into_iter().map(Into::into).collect(),
                inferred_badges: inferred_badges.into_iter().map(Into::into).collect(),
                blocks: blocks.into_iter().map(Into::into).collect(),
                timestamp_ms,
            },
            TimelineItemView::AssistantThinking {
                seq,
                item_id,
                text,
                timestamp_ms,
                ..
            } => {
                let headline = extract_thinking_headline(&text, true);
                Self::AssistantThinking {
                    seq,
                    item_id,
                    text,
                    headline,
                    timestamp_ms,
                }
            }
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
                blocks: blocks.into_iter().map(Into::into).collect(),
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
                    diff_files: diff_files.into_iter().map(Into::into).collect(),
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
            } => {
                let command_or_path = tool_primary_target(&detail);
                Self::PermissionRequest {
                    seq,
                    request_id,
                    title,
                    command_or_path,
                    detail: detail.into(),
                    allowed_decisions,
                    resolved_decision,
                    guardian_assessment: guardian_assessment.map(Into::into),
                    plan_approval: plan_approval.map(Into::into),
                    diff_files: diff_files.into_iter().map(Into::into).collect(),
                    timestamp_ms,
                }
            }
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
                questions: questions.into_iter().map(Into::into).collect(),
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
                blocks: blocks.into_iter().map(Into::into).collect(),
                timestamp_ms,
            },
        }
    }
}

impl From<AgentTimelineView> for FfiAgentTimeline {
    fn from(v: AgentTimelineView) -> Self {
        Self {
            revision: v.revision,
            host_id: v.host_id,
            agent: v.agent.map(Into::into),
            items: v.items.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<AgentTimelineDeltaView> for FfiAgentTimelineDelta {
    fn from(v: AgentTimelineDeltaView) -> Self {
        Self {
            revision: v.revision,
            host_id: v.host_id,
            agent: v.agent.map(Into::into),
            latest_seq: v.latest_seq,
            upserted_items: v.upserted_items.into_iter().map(Into::into).collect(),
            resolved_permissions: v.resolved_permissions,
            resolved_questions: v.resolved_questions,
        }
    }
}
