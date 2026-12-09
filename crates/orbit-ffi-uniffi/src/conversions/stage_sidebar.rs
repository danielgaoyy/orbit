use orbit_client_core::app_core::ClientThreadPref;
use orbit_client_core::sidebar::{
    FleetSidebarView, LaunchpadProjectView, SidebarConversationView, SidebarProjectGroupView,
    SidebarProjectSort, SidebarThreadFilter, SidebarWorkspaceGroupView,
};
use orbit_client_core::stage::{
    AgentStageDeltaView, AgentStageView, PendingPlanApprovalView, SessionBackgroundTaskKind,
    SessionBackgroundTaskStatus, SessionBackgroundTaskView, SessionInsightsView, SessionLinkView,
    SessionPullRequestView, SessionSubagentEntryView, SessionTouchedFileAction,
    SessionTouchedFileView, StageTurnView, TurnCompactionItemView, TurnFileDiffSummaryView,
    TurnFoldHintView, TurnLiveSegmentView, TurnWorkCountsView, WorkSummaryResultView,
};
use orbit_client_core::subagents::SubagentLineageStepView;

use crate::*;

impl From<TurnFileDiffSummaryView> for FfiTurnFileDiffSummary {
    fn from(v: TurnFileDiffSummaryView) -> Self {
        Self {
            path: v.path,
            additions: v.additions,
            deletions: v.deletions,
        }
    }
}

impl From<TurnWorkCountsView> for FfiTurnWorkCounts {
    fn from(v: TurnWorkCountsView) -> Self {
        Self {
            edited_file_count: v.edited_file_count,
            created_file_count: v.created_file_count,
            command_count: v.command_count,
            read_file_count: v.read_file_count,
            search_count: v.search_count,
            subagent_count: v.subagent_count,
            mcp_server_count: v.mcp_server_count,
            other_tool_count: v.other_tool_count,
            thought_count: v.thought_count,
            narration_count: v.narration_count,
            action_steps: v.action_steps,
            total_steps: v.total_steps,
            failed_count: v.failed_count,
            denied_count: v.denied_count,
            unrecovered_failure_count: v.unrecovered_failure_count,
            additions: v.additions,
            deletions: v.deletions,
        }
    }
}

impl From<WorkSummaryResultView> for FfiWorkSummaryResult {
    fn from(v: WorkSummaryResultView) -> Self {
        Self {
            counts: v.counts.into(),
            label: v.label,
            live_label: v.live_label,
            live_detail: v.live_detail,
            label_includes_failure: v.label_includes_failure,
        }
    }
}

impl From<TurnCompactionItemView> for FfiTurnCompactionItem {
    fn from(v: TurnCompactionItemView) -> Self {
        Self {
            seq: v.seq,
            label: v.label,
        }
    }
}

impl From<TurnLiveSegmentView> for FfiTurnLiveSegment {
    fn from(v: TurnLiveSegmentView) -> Self {
        match v {
            TurnLiveSegmentView::StepGroup {
                key,
                first_seq,
                items,
                summary,
                thought_duration_ms,
                work_duration_ms,
                started_at_ms,
                latest_activity_ms,
                has_following_content,
                has_running_step,
                work_ordinal,
                fold_hint,
            } => Self::StepGroup {
                key,
                first_seq,
                items: items.into_iter().map(Into::into).collect(),
                summary: summary.into(),
                thought_duration_ms,
                work_duration_ms,
                started_at_ms,
                latest_activity_ms,
                has_following_content,
                has_running_step,
                work_ordinal,
                fold_hint: fold_hint.map(Into::into),
            },
            TurnLiveSegmentView::AssistantMessage { key, item } => Self::AssistantMessage {
                key,
                item: item.into(),
            },
            TurnLiveSegmentView::AgentMessage { key, item } => Self::AgentMessage {
                key,
                item: item.into(),
            },
            TurnLiveSegmentView::Notice { key, item } => Self::Notice {
                key,
                item: item.into(),
            },
            TurnLiveSegmentView::Compaction { key, label } => Self::Compaction { key, label },
            TurnLiveSegmentView::Wakeup { key, label } => Self::Wakeup { key, label },
        }
    }
}

impl From<TurnFoldHintView> for FfiTurnFoldHint {
    fn from(v: TurnFoldHintView) -> Self {
        Self {
            threshold: v.threshold,
            recent_visible: v.recent_visible,
            hidden_count: v.hidden_count,
            is_worked_only_foldable: v.is_worked_only_foldable,
            trailing_failure_start: v.trailing_failure_start,
        }
    }
}

impl From<StageTurnView> for FfiStageTurn {
    fn from(v: StageTurnView) -> Self {
        Self {
            key: v.key,
            turn_index: v.turn_index,
            anchor_seq: v.anchor_seq,
            user_prompt: v.user_prompt.map(Into::into),
            agent_message: v.agent_message.map(Into::into),
            is_compaction_command: v.is_compaction_command,
            folded_steps: v.folded_steps.into_iter().map(Into::into).collect(),
            work_counts: v.work_counts.into(),
            work_summary_label: v.work_summary_label,
            work_summary_live_label: v.work_summary_live_label,
            work_summary_live_detail: v.work_summary_live_detail,
            work_summary_includes_failure: v.work_summary_includes_failure,
            thought_duration_ms: v.thought_duration_ms,
            work_duration_ms: v.work_duration_ms,
            turn_duration_ms: v.turn_duration_ms,
            terminal_reply: v.terminal_reply.map(Into::into),
            last_assistant_reply: v.last_assistant_reply.map(Into::into),
            notices: v.notices.into_iter().map(Into::into).collect(),
            compactions: v.compactions.into_iter().map(Into::into).collect(),
            live_segments: v.live_segments.into_iter().map(Into::into).collect(),
            turn_diffs: v.turn_diffs.into_iter().map(Into::into).collect(),
            has_error: v.has_error,
            has_unrecovered_error: v.has_unrecovered_error,
            has_active_item: v.has_active_item,
            started_at_ms: v.started_at_ms,
            completed_at_ms: v.completed_at_ms,
            latest_activity_ms: v.latest_activity_ms,
            latest_visible_progress_ms: v.latest_visible_progress_ms,
            fold_hint: v.fold_hint.map(Into::into),
            display_segments: v
                .display_segments
                .map(|segs| segs.into_iter().map(Into::into).collect()),
            has_visible_body: v.has_visible_body,
            fork_up_to_seq: v.fork_up_to_seq,
            footer_reply_text: v.footer_reply_text,
            effective_work_duration_ms: v.effective_work_duration_ms,
            trailing_activity_started_at_ms: v.trailing_activity_started_at_ms,
        }
    }
}

impl From<SessionTouchedFileAction> for FfiSessionTouchedFileAction {
    fn from(v: SessionTouchedFileAction) -> Self {
        match v {
            SessionTouchedFileAction::Created => Self::Created,
            SessionTouchedFileAction::Edited => Self::Edited,
            SessionTouchedFileAction::Read => Self::Read,
        }
    }
}

impl From<SessionTouchedFileView> for FfiSessionTouchedFile {
    fn from(v: SessionTouchedFileView) -> Self {
        Self {
            path: v.path,
            display_path: v.display_path,
            action: v.action.into(),
            additions: v.additions,
            deletions: v.deletions,
            last_seq: v.last_seq,
        }
    }
}

impl From<SessionBackgroundTaskKind> for FfiSessionBackgroundTaskKind {
    fn from(v: SessionBackgroundTaskKind) -> Self {
        match v {
            SessionBackgroundTaskKind::Shell => Self::Shell,
            SessionBackgroundTaskKind::Wakeup | SessionBackgroundTaskKind::Timer => Self::Wakeup,
            SessionBackgroundTaskKind::Queued => Self::Queued,
        }
    }
}

impl From<SessionBackgroundTaskStatus> for FfiSessionBackgroundTaskStatus {
    fn from(v: SessionBackgroundTaskStatus) -> Self {
        match v {
            SessionBackgroundTaskStatus::Running => Self::Running,
            SessionBackgroundTaskStatus::Queued => Self::Queued,
        }
    }
}

impl From<SessionBackgroundTaskView> for FfiSessionBackgroundTask {
    fn from(v: SessionBackgroundTaskView) -> Self {
        Self {
            id: v.id,
            kind: v.kind.into(),
            title: v.title,
            subtitle: v.subtitle,
            status: v.status.into(),
            started_at_ms: v.started_at_ms,
            command: v.command,
            output_preview: v.output_preview,
            log_path: v.log_path,
        }
    }
}

impl From<SubagentLineageStepView> for FfiSubagentLineageStep {
    fn from(v: SubagentLineageStepView) -> Self {
        Self {
            host_id: v.host_id,
            agent_id: v.agent_id,
            title: v.title,
        }
    }
}

impl From<SessionPullRequestView> for FfiSessionPullRequest {
    fn from(v: SessionPullRequestView) -> Self {
        Self {
            url: v.url,
            number: v.number,
            repo: v.repo,
            title: v.title,
            last_seq: v.last_seq,
        }
    }
}

impl From<SessionLinkView> for FfiSessionLink {
    fn from(v: SessionLinkView) -> Self {
        Self {
            url: v.url,
            label: v.label,
            host: v.host,
            last_seq: v.last_seq,
        }
    }
}

impl From<SessionSubagentEntryView> for FfiSessionSubagentEntry {
    fn from(v: SessionSubagentEntryView) -> Self {
        Self {
            id: v.id,
            role: v.role,
            prompt_preview: v.prompt_preview,
            status: v.status.into(),
            child_agent_id: v.child_agent_id,
            provider_subagent_id: v.provider_subagent_id,
            last_seq: v.last_seq,
            host_id: v.host_id,
            host_name: v.host_name,
            parent_agent_id: v.parent_agent_id,
            parent_host_id: v.parent_host_id,
            depth: v.depth,
            lineage: v.lineage.into_iter().map(Into::into).collect(),
            avatar_slug: v.avatar_slug,
        }
    }
}

impl From<SessionInsightsView> for FfiSessionInsights {
    fn from(v: SessionInsightsView) -> Self {
        Self {
            plan_steps: v.plan_steps,
            outline_prompts: v.outline_prompts,
            touched_files: v.touched_files.into_iter().map(Into::into).collect(),
            background_tasks: v.background_tasks.into_iter().map(Into::into).collect(),
            subagents: v.subagents.into_iter().map(Into::into).collect(),
            detected_local_urls: v.detected_local_urls,
            ancestor_lineage: v.ancestor_lineage.into_iter().map(Into::into).collect(),
            pull_requests: v.pull_requests.into_iter().map(Into::into).collect(),
            detected_links: v.detected_links.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<AgentStageView> for FfiAgentStage {
    fn from(v: AgentStageView) -> Self {
        Self {
            revision: v.revision,
            host_id: v.host_id,
            agent: v.agent.map(Into::into),
            turns: v.turns.into_iter().map(Into::into).collect(),
            pending_permissions: v.pending_permissions.into_iter().map(Into::into).collect(),
            pending_questions: v.pending_questions.into_iter().map(Into::into).collect(),
            session_turn_diffs: v.session_turn_diffs.into_iter().map(Into::into).collect(),
            insights: v.insights.into(),
            latest_seq: v.latest_seq,
            pending_plan_approval: v.pending_plan_approval.map(Into::into),
        }
    }
}

impl From<PendingPlanApprovalView> for FfiPendingPlanApproval {
    fn from(v: PendingPlanApprovalView) -> Self {
        Self {
            seq: v.seq,
            request_id: v.request_id,
            title: v.title,
            plan_markdown: v.plan_markdown,
            plan_title: v.plan_title,
            plan_file_path: v.plan_file_path,
            summary: v.summary,
            allowed_prompts: v.allowed_prompts,
            source: v.source,
            blocks: v.blocks.into_iter().map(Into::into).collect(),
            timestamp_ms: v.timestamp_ms,
        }
    }
}

impl From<AgentStageDeltaView> for FfiAgentStageDelta {
    fn from(v: AgentStageDeltaView) -> Self {
        Self {
            revision: v.revision,
            host_id: v.host_id,
            agent: v.agent.map(Into::into),
            replace_from_turn_index: v.replace_from_turn_index,
            changed_turns: v.changed_turns.into_iter().map(Into::into).collect(),
            total_turn_count: v.total_turn_count,
            pending_permissions: v.pending_permissions.into_iter().map(Into::into).collect(),
            pending_questions: v.pending_questions.into_iter().map(Into::into).collect(),
            session_turn_diffs: v.session_turn_diffs.into_iter().map(Into::into).collect(),
            insights: v.insights.into(),
            latest_seq: v.latest_seq,
            reset: v.reset,
            aux_revision: v.aux_revision,
            aux_unchanged: v.aux_unchanged,
            window_start_turn_index: v.window_start_turn_index,
            has_older_turns: v.has_older_turns,
            oldest_loaded_seq: v.oldest_loaded_seq,
            has_older_history: v.has_older_history,
            active_turn_key: v.active_turn_key,
            pending_plan_approval: v.pending_plan_approval.map(Into::into),
        }
    }
}

impl From<FfiSidebarProjectSort> for SidebarProjectSort {
    fn from(v: FfiSidebarProjectSort) -> Self {
        match v {
            FfiSidebarProjectSort::Recent => Self::Recent,
            FfiSidebarProjectSort::Alphabetical => Self::Alphabetical,
            FfiSidebarProjectSort::Manual => Self::Manual,
        }
    }
}

impl From<FfiSidebarThreadFilter> for SidebarThreadFilter {
    fn from(v: FfiSidebarThreadFilter) -> Self {
        match v {
            FfiSidebarThreadFilter::All => Self::All,
            FfiSidebarThreadFilter::ActiveUnread => Self::ActiveUnread,
        }
    }
}

impl From<SidebarConversationView> for FfiSidebarConversation {
    fn from(v: SidebarConversationView) -> Self {
        Self {
            host_id: v.host_id,
            agent: v.agent.into(),
            is_worktree: v.is_worktree,
            is_pinned: v.is_pinned,
            is_unread: v.is_unread,
            seen_seq: v.seen_seq,
        }
    }
}

impl From<SidebarWorkspaceGroupView> for FfiSidebarWorkspaceGroup {
    fn from(v: SidebarWorkspaceGroupView) -> Self {
        Self {
            workspace_id: v.workspace_id,
            title: v.title,
            mission_goal: v.mission_goal,
            cwd: v.cwd,
            git_branch: v.git_branch,
            is_worktree: v.is_worktree,
            board_revision: v.board_revision,
            has_conflict: v.has_conflict,
            peer_count: v.peer_count,
            running_count: v.running_count,
            unread_count: v.unread_count,
            is_multi_agent: v.is_multi_agent,
            is_curated: v.is_curated,
            conversations: v.conversations.into_iter().map(Into::into).collect(),
            scope_key: v.scope_key,
            is_collapsed: v.is_collapsed,
        }
    }
}

impl From<SidebarProjectGroupView> for FfiSidebarProjectGroup {
    fn from(v: SidebarProjectGroupView) -> Self {
        Self {
            id: v.id,
            host_id: v.host_id,
            name: v.name,
            primary_cwd: v.primary_cwd,
            directories: v.directories,
            git_branch: v.git_branch,
            is_git_repo: v.is_git_repo,
            nested_git_repos: v.nested_git_repos.into_iter().map(Into::into).collect(),
            pinned_project_id: v.pinned_project_id,
            is_home_workspace: v.is_home_workspace,
            sort_weight_ms: v.sort_weight_ms,
            sort_order_key: v.sort_order_key,
            conversations: v.conversations.into_iter().map(Into::into).collect(),
            workspaces: v.workspaces.into_iter().map(Into::into).collect(),
            unclassified_conversations: v
                .unclassified_conversations
                .into_iter()
                .map(Into::into)
                .collect(),
            workspace_ids: v.workspace_ids,
            scope_key: v.scope_key,
            is_collapsed: v.is_collapsed,
        }
    }
}

impl From<LaunchpadProjectView> for FfiLaunchpadProject {
    fn from(v: LaunchpadProjectView) -> Self {
        Self {
            id: v.id,
            host_id: v.host_id,
            name: v.name,
            path: v.path,
            branch: v.branch,
            is_git_repo: v.is_git_repo,
            nested_git_repos: v.nested_git_repos.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<FleetSidebarView> for FfiFleetSidebar {
    fn from(v: FleetSidebarView) -> Self {
        Self {
            revision: v.revision,
            projects: v.projects.into_iter().map(Into::into).collect(),
            launchpad_projects: v.launchpad_projects.into_iter().map(Into::into).collect(),
            needs_attention: v.needs_attention.into_iter().map(Into::into).collect(),
            pinned_conversations: v.pinned_conversations.into_iter().map(Into::into).collect(),
            sort: match v.sort {
                SidebarProjectSort::Recent => FfiSidebarProjectSort::Recent,
                SidebarProjectSort::Alphabetical => FfiSidebarProjectSort::Alphabetical,
                SidebarProjectSort::Manual => FfiSidebarProjectSort::Manual,
            },
            filter: match v.filter {
                SidebarThreadFilter::All => FfiSidebarThreadFilter::All,
                SidebarThreadFilter::ActiveUnread => FfiSidebarThreadFilter::ActiveUnread,
            },
        }
    }
}

impl From<orbit_protocol::ActiveTurnSendBehavior> for FfiActiveTurnSendBehavior {
    fn from(v: orbit_protocol::ActiveTurnSendBehavior) -> Self {
        match v {
            orbit_protocol::ActiveTurnSendBehavior::Queue => Self::Queue,
            orbit_protocol::ActiveTurnSendBehavior::Steer => Self::Steer,
        }
    }
}

impl From<FfiActiveTurnSendBehavior> for orbit_protocol::ActiveTurnSendBehavior {
    fn from(v: FfiActiveTurnSendBehavior) -> Self {
        match v {
            FfiActiveTurnSendBehavior::Queue => Self::Queue,
            FfiActiveTurnSendBehavior::Steer => Self::Steer,
        }
    }
}

impl From<orbit_protocol::StepDisplayMode> for FfiStepDisplayMode {
    fn from(v: orbit_protocol::StepDisplayMode) -> Self {
        match v {
            orbit_protocol::StepDisplayMode::AlwaysCollapsed => Self::AlwaysCollapsed,
            orbit_protocol::StepDisplayMode::ExpandActive => Self::ExpandActive,
            orbit_protocol::StepDisplayMode::AlwaysExpanded => Self::AlwaysExpanded,
        }
    }
}

impl From<FfiStepDisplayMode> for orbit_protocol::StepDisplayMode {
    fn from(v: FfiStepDisplayMode) -> Self {
        match v {
            FfiStepDisplayMode::AlwaysCollapsed => Self::AlwaysCollapsed,
            FfiStepDisplayMode::ExpandActive => Self::ExpandActive,
            FfiStepDisplayMode::AlwaysExpanded => Self::AlwaysExpanded,
        }
    }
}

impl From<orbit_protocol::ClientUiPreferencesView> for FfiClientUiPreferences {
    fn from(v: orbit_protocol::ClientUiPreferencesView) -> Self {
        Self {
            revision: v.revision,
            updated_at_ms: v.updated_at_ms,
            sidebar_sort_mode: match v.sidebar_sort_mode {
                orbit_protocol::SidebarSortMode::Recent => FfiSidebarProjectSort::Recent,
                orbit_protocol::SidebarSortMode::Alphabetical => {
                    FfiSidebarProjectSort::Alphabetical
                }
                orbit_protocol::SidebarSortMode::Manual => FfiSidebarProjectSort::Manual,
            },
            sidebar_filter_mode: match v.sidebar_filter_mode {
                orbit_protocol::SidebarFilterMode::All => FfiSidebarThreadFilter::All,
                orbit_protocol::SidebarFilterMode::ActiveUnread => {
                    FfiSidebarThreadFilter::ActiveUnread
                }
            },
            collapsed_project_ids: v.collapsed_project_ids,
            collapsed_workspace_ids: v.collapsed_workspace_ids,
            hidden_project_keys: v.hidden_project_keys,
            thread_manual_order: v.thread_manual_order.into_iter().collect(),
            active_turn_send_behavior: v.active_turn_send_behavior.into(),
            step_display_mode: v.step_display_mode.into(),
            coalesce_exploration: v.coalesce_exploration,
            default_session_mode: v.default_session_mode,
            default_provider: v.default_provider,
            default_model_by_provider: v.default_model_by_provider.into_iter().collect(),
            default_effort_by_provider: v.default_effort_by_provider.into_iter().collect(),
            default_fast_mode_by_provider: v.default_fast_mode_by_provider.into_iter().collect(),
            default_use_worktree: v.default_use_worktree,
            worktree_branch_prefix: v.worktree_branch_prefix,
            theme_mode: v.theme_mode,
            locale: v.locale,
            enter_to_send: v.enter_to_send,
            notify_on_approval: v.notify_on_approval,
            notify_on_turn_complete: v.notify_on_turn_complete,
            notify_on_agent_error: v.notify_on_agent_error,
            notify_on_goal_finished: v.notify_on_goal_finished,
            notify_sound_enabled: v.notify_sound_enabled,
            notify_quiet_hours_enabled: v.notify_quiet_hours_enabled,
            notify_quiet_start_hour: v.notify_quiet_start_hour,
            notify_quiet_end_hour: v.notify_quiet_end_hour,
            pa_last_visit_ms: v.pa_last_visit_ms.into_iter().collect(),
            dismissed_goal_ids: v.dismissed_goal_ids,
        }
    }
}

impl From<FfiClientUiPreferencesPatch> for orbit_protocol::ClientUiPreferencesPatch {
    fn from(v: FfiClientUiPreferencesPatch) -> Self {
        Self {
            sidebar_sort_mode: v.sidebar_sort_mode.map(|s| match s {
                FfiSidebarProjectSort::Recent => orbit_protocol::SidebarSortMode::Recent,
                FfiSidebarProjectSort::Alphabetical => {
                    orbit_protocol::SidebarSortMode::Alphabetical
                }
                FfiSidebarProjectSort::Manual => orbit_protocol::SidebarSortMode::Manual,
            }),
            sidebar_filter_mode: v.sidebar_filter_mode.map(|f| match f {
                FfiSidebarThreadFilter::All => orbit_protocol::SidebarFilterMode::All,
                FfiSidebarThreadFilter::ActiveUnread => {
                    orbit_protocol::SidebarFilterMode::ActiveUnread
                }
            }),
            collapsed_project_ids: v.collapsed_project_ids.map(|m| m.into_iter().collect()),
            collapsed_workspace_ids: v.collapsed_workspace_ids.map(|m| m.into_iter().collect()),
            hidden_project_keys: v.hidden_project_keys.map(|m| m.into_iter().collect()),
            thread_manual_order: v.thread_manual_order.map(|m| m.into_iter().collect()),
            active_turn_send_behavior: v.active_turn_send_behavior.map(Into::into),
            step_display_mode: v.step_display_mode.map(Into::into),
            coalesce_exploration: v.coalesce_exploration,
            default_session_mode: v.default_session_mode,
            default_provider: v.default_provider,
            default_use_worktree: v.default_use_worktree,
            worktree_branch_prefix: v.worktree_branch_prefix,
            theme_mode: v.theme_mode,
            locale: v.locale,
            enter_to_send: v.enter_to_send,
            pa_last_visit_ms: v.pa_last_visit_ms.map(|m| m.into_iter().collect()),
            dismissed_goal_ids_add: v.dismissed_goal_ids_add,
            ..Default::default()
        }
    }
}

impl From<FfiThreadPrefSeed> for ClientThreadPref {
    fn from(v: FfiThreadPrefSeed) -> Self {
        Self {
            host_id: v.host_id,
            agent_id: v.agent_id,
            seen_seq: v.seen_seq,
            is_pinned: v.is_pinned,
            pinned_order: v.pinned_order,
            updated_at_ms: v.updated_at_ms,
        }
    }
}
