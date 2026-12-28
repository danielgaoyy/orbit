use orbit_client_core::app_core::ClientThreadPref;
use orbit_client_core::sidebar::{
    FleetSidebarView, LaunchpadProjectView, SidebarConversationView, SidebarProjectGroupView,
    SidebarProjectSort, SidebarThreadFilter, SidebarWorkspaceGroupView,
};
use orbit_client_core::stage::{
    AgentStageDeltaView, AgentStageView, PendingPlanApprovalView, SessionBackgroundTaskKind,
    SessionBackgroundTaskStatus, SessionBackgroundTaskView, SessionInsightsView, SessionLinkView,
    SessionPullRequestView, SessionSubagentEntryView, SessionTouchedFileAction,
    SessionTouchedFileView, StageActivityBackgroundTaskInput, StageActivityWaveInput,
    StageActivityWavePartKind, StageActivityWavePartView, StageActivityWavePrimarySection,
    StageActivityWaveTone, StageActivityWaveView, StageTurnView, TurnCompactionItemView,
    TurnFileDiffSummaryView, TurnFoldHintView, TurnLiveSegmentView, TurnWorkCountsView,
    WorkSummaryClauseKind, WorkSummaryClauseView, WorkSummaryResultView,
};
use orbit_client_core::subagents::SubagentLineageStepView;

use crate::*;

ffi_from_struct!(TurnFileDiffSummaryView => FfiTurnFileDiffSummary { path, additions, deletions });
ffi_from_struct!(TurnWorkCountsView => FfiTurnWorkCounts {
    edited_file_count, created_file_count, command_count, read_file_count, search_count,
    subagent_count, mcp_server_count, other_tool_count, thought_count, narration_count,
    action_steps, total_steps, failed_count, denied_count, unrecovered_failure_count,
    additions, deletions
});
ffi_from_enum!(WorkSummaryClauseKind => FfiWorkSummaryClauseKind {
    EditedFiles, CreatedFiles, ReadFiles, SearchedFiles, LookedForFiles, SearchedWeb,
    RanCommands, RanAgents, UsedIntegration, UsedTools, UpdatedPlan, Thought,
    AskedQuestion, CheckedPermissions, Notes, Declined, CompletedSteps
});
ffi_from_struct!(WorkSummaryClauseView => FfiWorkSummaryClause { kind, count, target, failed });
ffi_from_struct!(WorkSummaryResultView => FfiWorkSummaryResult {
    counts, label, live_label, live_detail, label_includes_failure, vec clauses
});
ffi_from_struct!(TurnCompactionItemView => FfiTurnCompactionItem { seq, label });
ffi_from_data_enum!(TurnLiveSegmentView => FfiTurnLiveSegment {
    StepGroup {
        key, first_seq, vec items, summary, thought_duration_ms, work_duration_ms,
        started_at_ms, latest_activity_ms, has_following_content, has_running_step,
        work_ordinal, opt fold_hint
    },
    AssistantMessage { key, item },
    AgentMessage { key, item },
    Notice { key, item },
    Compaction { key, label },
    Wakeup { key, label },
});
ffi_from_struct!(TurnFoldHintView => FfiTurnFoldHint {
    threshold, recent_visible, hidden_count, is_worked_only_foldable, trailing_failure_start
});
impl From<StageTurnView> for FfiStageTurn {
    fn from(v: StageTurnView) -> Self {
        // When `live_segments` (or `display_segments`) is populated, every step and assistant
        // message is already present there with full `blocks` and `diff_files`, while
        // `last_assistant_reply` (which already omits `blocks`) and `footer_reply_text` preserve
        // lightweight metadata & copy fallbacks. Dropping the duplicate `folded_steps` and
        // `terminal_reply` mirrors `compact_stage_turn_for_ohos` and cuts UniFFI transfer +
        // Apple/Android StageStore memory by ~40–60% with zero rendering regressions.
        let has_segments = !v.live_segments.is_empty()
            || v.display_segments.as_ref().is_some_and(|ds| !ds.is_empty());
        let folded_steps = if has_segments {
            Vec::new()
        } else {
            ffi_vec(v.folded_steps)
        };
        let terminal_reply = if has_segments {
            None
        } else {
            v.terminal_reply.map(Into::into)
        };
        Self {
            key: v.key,
            turn_index: v.turn_index,
            anchor_seq: v.anchor_seq,
            user_prompt: v.user_prompt.map(Into::into),
            agent_message: v.agent_message.map(Into::into),
            is_compaction_command: v.is_compaction_command,
            folded_steps,
            work_counts: v.work_counts.into(),
            work_summary_label: v.work_summary_label,
            work_summary_live_label: v.work_summary_live_label,
            work_summary_live_detail: v.work_summary_live_detail,
            work_summary_includes_failure: v.work_summary_includes_failure,
            thought_duration_ms: v.thought_duration_ms,
            work_duration_ms: v.work_duration_ms,
            turn_duration_ms: v.turn_duration_ms,
            terminal_reply,
            last_assistant_reply: v.last_assistant_reply.map(Into::into),
            notices: ffi_vec(v.notices),
            compactions: ffi_vec(v.compactions),
            live_segments: ffi_vec(v.live_segments),
            turn_diffs: ffi_vec(v.turn_diffs),
            has_error: v.has_error,
            has_unrecovered_error: v.has_unrecovered_error,
            has_active_item: v.has_active_item,
            started_at_ms: v.started_at_ms,
            completed_at_ms: v.completed_at_ms,
            latest_activity_ms: v.latest_activity_ms,
            latest_visible_progress_ms: v.latest_visible_progress_ms,
            fold_hint: v.fold_hint.map(Into::into),
            display_segments: v.display_segments.map(ffi_vec),
            has_visible_body: v.has_visible_body,
            fork_up_to_seq: v.fork_up_to_seq,
            footer_reply_text: v.footer_reply_text,
            effective_work_duration_ms: v.effective_work_duration_ms,
            trailing_activity_started_at_ms: v.trailing_activity_started_at_ms,
            turn_revision: v.turn_revision,
            work_summary_clauses: ffi_vec(v.work_summary_clauses),
        }
    }
}
ffi_from_enum!(SessionTouchedFileAction => FfiSessionTouchedFileAction { Created, Edited, Read });
ffi_from_struct!(SessionTouchedFileView => FfiSessionTouchedFile {
    path, display_path, action, additions, deletions, last_seq, short_label
});

impl From<SessionBackgroundTaskKind> for FfiSessionBackgroundTaskKind {
    fn from(v: SessionBackgroundTaskKind) -> Self {
        match v {
            SessionBackgroundTaskKind::Shell => Self::Shell,
            SessionBackgroundTaskKind::Wakeup => Self::Wakeup,
            SessionBackgroundTaskKind::Timer => Self::Timer,
            SessionBackgroundTaskKind::Queued => Self::Queued,
        }
    }
}

impl From<FfiSessionBackgroundTaskKind> for SessionBackgroundTaskKind {
    fn from(v: FfiSessionBackgroundTaskKind) -> Self {
        match v {
            FfiSessionBackgroundTaskKind::Shell => Self::Shell,
            FfiSessionBackgroundTaskKind::Wakeup => Self::Wakeup,
            FfiSessionBackgroundTaskKind::Timer => Self::Timer,
            FfiSessionBackgroundTaskKind::Queued => Self::Queued,
        }
    }
}

ffi_from_enum!(StageActivityWavePartKind => FfiStageActivityWavePartKind {
    AwaitingSubagents, RunningSubagents, BackgroundTasks, Timers, Goal
});
ffi_from_enum!(StageActivityWaveTone => FfiStageActivityWaveTone { Normal, Warning });
ffi_from_enum!(StageActivityWavePrimarySection => FfiStageActivityWavePrimarySection {
    Subagents, Tasks, Goals
});
ffi_from_struct!(StageActivityWavePartView => FfiStageActivityWavePart { kind, count, tone });
ffi_from_struct!(StageActivityWaveView => FfiStageActivityWave {
    vec parts, secondary_hint, tone, primary_section, awaiting_subagent_count,
    running_subagent_count, background_task_count, armed_timer_count, has_goal
});

impl From<FfiStageActivityBackgroundTaskInput> for StageActivityBackgroundTaskInput {
    fn from(v: FfiStageActivityBackgroundTaskInput) -> Self {
        Self {
            id: v.id,
            kind: v.kind.into(),
            title: v.title,
            command: v.command,
        }
    }
}

impl From<FfiStageActivityWaveInput> for StageActivityWaveInput {
    fn from(v: FfiStageActivityWaveInput) -> Self {
        Self {
            running_subagents_count: v.running_subagents_count,
            awaiting_subagents_count: v.awaiting_subagents_count,
            running_background_tasks: v
                .running_background_tasks
                .into_iter()
                .map(Into::into)
                .collect(),
            armed_timers_count: v.armed_timers_count,
            has_active_goal: v.has_active_goal,
            is_foreground_running: v.is_foreground_running,
        }
    }
}

ffi_from_enum!(SessionBackgroundTaskStatus => FfiSessionBackgroundTaskStatus { Running, Queued });
ffi_from_struct!(SessionBackgroundTaskView => FfiSessionBackgroundTask {
    id, kind, title, subtitle, status, started_at_ms, command, output_preview, log_path
});
ffi_from_struct!(SubagentLineageStepView => FfiSubagentLineageStep { host_id, agent_id, title });
ffi_from_struct!(SessionPullRequestView => FfiSessionPullRequest { url, number, repo, title, last_seq });
ffi_from_struct!(SessionLinkView => FfiSessionLink { url, label, host, last_seq });
ffi_from_struct!(SessionSubagentEntryView => FfiSessionSubagentEntry {
    id, role, prompt_preview, status, child_agent_id, provider_subagent_id, last_seq, host_id,
    host_name, parent_agent_id, parent_host_id, depth, vec lineage, avatar_slug,
    opt provider, model, updated_at_ms
});
ffi_from_struct!(SessionInsightsView => FfiSessionInsights {
    plan_steps, outline_prompts, vec touched_files, vec background_tasks, vec subagents,
    detected_local_urls, vec ancestor_lineage, vec pull_requests, vec detected_links
});
ffi_from_struct!(AgentStageView => FfiAgentStage {
    revision, host_id, opt agent, vec turns, vec pending_permissions, vec pending_questions,
    vec session_turn_diffs, insights, latest_seq, opt pending_plan_approval
});
ffi_from_struct!(PendingPlanApprovalView => FfiPendingPlanApproval {
    seq, request_id, title, plan_markdown, plan_title, plan_file_path, summary,
    allowed_prompts, source, vec blocks, timestamp_ms
});
ffi_from_struct!(orbit_client_core::stage::StageTailSegmentPatchView => FfiStageTailSegmentPatch {
    turn_key, keep_live_prefix, keep_display_prefix, preserve_opening_items
});
ffi_from_struct!(AgentStageDeltaView => FfiAgentStageDelta {
    revision, host_id, opt agent, replace_from_turn_index, vec changed_turns, total_turn_count,
    vec pending_permissions, vec pending_questions, vec session_turn_diffs, insights, latest_seq,
    reset, aux_revision, aux_unchanged, window_start_turn_index, has_older_turns,
    oldest_loaded_seq, has_older_history, active_turn_key, opt pending_plan_approval,
    opt tail_segment_patch
});
ffi_bi_enum!(SidebarProjectSort <=> FfiSidebarProjectSort { Recent, Alphabetical, Manual });
ffi_bi_enum!(SidebarThreadFilter <=> FfiSidebarThreadFilter { All, ActiveUnread });
ffi_bi_enum!(orbit_protocol::SidebarSortMode <=> FfiSidebarProjectSort {
    Recent, Alphabetical, Manual
});
ffi_bi_enum!(orbit_protocol::SidebarFilterMode <=> FfiSidebarThreadFilter { All, ActiveUnread });
ffi_from_struct!(SidebarConversationView => FfiSidebarConversation {
    host_id, agent, is_worktree, is_pinned, is_unread, seen_seq
});
ffi_from_struct!(SidebarWorkspaceGroupView => FfiSidebarWorkspaceGroup {
    workspace_id, title, mission_goal, cwd, git_branch, is_worktree, board_revision,
    has_conflict, peer_count, running_count, awaiting_count, unread_count, is_multi_agent,
    is_curated, vec conversations, scope_key, is_collapsed
});
ffi_from_struct!(SidebarProjectGroupView => FfiSidebarProjectGroup {
    id, host_id, name, primary_cwd, directories, git_branch, is_git_repo, vec nested_git_repos,
    pinned_project_id, is_home_workspace, sort_weight_ms, sort_order_key, vec conversations,
    vec workspaces, vec unclassified_conversations, workspace_ids, scope_key, is_collapsed
});
ffi_from_struct!(LaunchpadProjectView => FfiLaunchpadProject {
    id, host_id, name, path, branch, is_git_repo, vec nested_git_repos
});
ffi_from_struct!(FleetSidebarView => FfiFleetSidebar {
    revision, vec projects, vec launchpad_projects, vec needs_attention,
    vec pinned_conversations, sort, filter
});
ffi_bi_enum!(orbit_protocol::ActiveTurnSendBehavior <=> FfiActiveTurnSendBehavior { Queue, Steer });
ffi_bi_enum!(orbit_protocol::StepDisplayMode <=> FfiStepDisplayMode {
    AlwaysCollapsed, ExpandActive, AlwaysExpanded
});
ffi_from_struct!(orbit_protocol::ClientUiPreferencesView => FfiClientUiPreferences {
    revision, updated_at_ms, sidebar_sort_mode, sidebar_filter_mode, collapsed_project_ids,
    collapsed_workspace_ids, hidden_project_keys, col thread_manual_order,
    active_turn_send_behavior, step_display_mode, coalesce_exploration, default_session_mode,
    default_provider, col default_model_by_provider, col default_effort_by_provider,
    col default_fast_mode_by_provider, default_use_worktree, worktree_branch_prefix, theme_mode,
    locale, enter_to_send, notify_on_approval, notify_on_turn_complete, notify_on_agent_error,
    notify_on_goal_finished, notify_sound_enabled, notify_quiet_hours_enabled,
    notify_quiet_start_hour, notify_quiet_end_hour, col pa_last_visit_ms, dismissed_goal_ids
});
ffi_from_struct!(FfiClientUiPreferencesPatch => orbit_protocol::ClientUiPreferencesPatch {
    opt sidebar_sort_mode, opt sidebar_filter_mode, opt_col collapsed_project_ids,
    opt_col collapsed_workspace_ids, opt_col hidden_project_keys, opt_col thread_manual_order,
    opt active_turn_send_behavior, opt step_display_mode, coalesce_exploration,
    default_session_mode, default_provider, default_use_worktree, worktree_branch_prefix,
    theme_mode, locale, enter_to_send, opt_col pa_last_visit_ms, dismissed_goal_ids_add,
    ..Default::default()
});
ffi_from_struct!(FfiThreadPrefSeed => ClientThreadPref {
    host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
});
