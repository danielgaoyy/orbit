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

ffi_from_struct!(TurnFileDiffSummaryView => FfiTurnFileDiffSummary { path, additions, deletions });
ffi_from_struct!(TurnWorkCountsView => FfiTurnWorkCounts {
    edited_file_count, created_file_count, command_count, read_file_count, search_count,
    subagent_count, mcp_server_count, other_tool_count, thought_count, narration_count,
    action_steps, total_steps, failed_count, denied_count, unrecovered_failure_count,
    additions, deletions
});
ffi_from_struct!(WorkSummaryResultView => FfiWorkSummaryResult {
    counts, label, live_label, live_detail, label_includes_failure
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
ffi_from_struct!(StageTurnView => FfiStageTurn {
    key, turn_index, anchor_seq, opt user_prompt, opt agent_message, is_compaction_command,
    vec folded_steps, work_counts, work_summary_label, work_summary_live_label,
    work_summary_live_detail, work_summary_includes_failure, thought_duration_ms, work_duration_ms,
    turn_duration_ms, opt terminal_reply, opt last_assistant_reply, vec notices, vec compactions,
    vec live_segments, vec turn_diffs, has_error, has_unrecovered_error, has_active_item,
    started_at_ms, completed_at_ms, latest_activity_ms, latest_visible_progress_ms, opt fold_hint,
    opt_vec display_segments, has_visible_body, fork_up_to_seq, footer_reply_text,
    effective_work_duration_ms, trailing_activity_started_at_ms
});
ffi_from_enum!(SessionTouchedFileAction => FfiSessionTouchedFileAction { Created, Edited, Read });
ffi_from_struct!(SessionTouchedFileView => FfiSessionTouchedFile {
    path, display_path, action, additions, deletions, last_seq
});

impl From<SessionBackgroundTaskKind> for FfiSessionBackgroundTaskKind {
    fn from(v: SessionBackgroundTaskKind) -> Self {
        match v {
            SessionBackgroundTaskKind::Shell => Self::Shell,
            SessionBackgroundTaskKind::Wakeup | SessionBackgroundTaskKind::Timer => Self::Wakeup,
            SessionBackgroundTaskKind::Queued => Self::Queued,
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
ffi_from_struct!(AgentStageDeltaView => FfiAgentStageDelta {
    revision, host_id, opt agent, replace_from_turn_index, vec changed_turns, total_turn_count,
    vec pending_permissions, vec pending_questions, vec session_turn_diffs, insights, latest_seq,
    reset, aux_revision, aux_unchanged, window_start_turn_index, has_older_turns,
    oldest_loaded_seq, has_older_history, active_turn_key, opt pending_plan_approval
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
    has_conflict, peer_count, running_count, unread_count, is_multi_agent, is_curated,
    vec conversations, scope_key, is_collapsed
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
