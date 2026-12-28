use orbit_client_core::app_core::{
    AgentCardView, ClientProjectView, DirectoryListingView, FleetOverviewView, HostCardView,
    LocalBootstrapStatusView,
};
use orbit_client_core::contract::GitReposInspectionView;
use orbit_protocol::{
    AttentionState, DirectoryEntry, DiscoveredProject, NestedGitRepo, ProviderModelCatalog,
    ProviderModelSpec, ProviderQuotaSnapshot, ProviderSubagentDescriptor, ProviderSubagentEvent,
    ProviderSubagentStatus, QuotaWindow, ScheduleKind, ScheduleRunRecord, ScheduleRunStatus,
    ScheduleSpec, ScheduleStatus, ScheduleTarget, TerminalSummary, ThinkingOptionSpec,
    TimelinePayload, ToolCallDetail, WorkspaceBoardSnapshot, WorkspaceClusterSuggestion,
    WorkspaceEventKind, WorkspaceEventRecord, WorkspaceOrganizeEvent, WorkspaceOrganizePhase,
    WorkspaceSummary,
};

use super::ffi_vec;
use crate::*;

ffi_from_struct!(ClientProjectView => FfiClientProject {
    project_id, host_id, name, directories, updated_at_ms
});
ffi_from_struct!(HostCardView => FfiHostCard {
    host_id, display_name, hostname, custom_name, ssh_alias, route_mode, remote_daemon_port,
    custom_direct_endpoint, via_ssh_tunnel, last_ping_ms, daemon_version,
    daemon_protocol_version, client_protocol_version, os_arch, daemon_pubkey_b64,
    direct_endpoints, relay_url, connection_state, last_error, vec available_providers,
    workspace_count, agent_count, pending_approval_count, supports_server_queue, is_local,
    mesh_participate, supports_safe_queue_flush, board_cas_supported,
    composer_draft_sync_supported, supports_rich_side_sessions, supports_cli_install,
    supports_command_kernel_v2
});
ffi_from_struct!(LocalBootstrapStatusView => FfiLocalBootstrapStatus {
    stage, error, opted_out
});
ffi_from_struct!(FleetOverviewView => FfiFleetOverview |v| {
    revision,
    total_pending_approvals,
    hosts: ffi_vec(v.hosts),
    projects: ffi_vec(v.projects),
    project_order,
    local_bootstrap: Some(v.local_bootstrap.into()),
});
ffi_from_struct!(NestedGitRepo => FfiNestedGitRepo { path, relative_path, name, git_branch });
ffi_from_struct!(GitReposInspectionView => FfiGitReposInspection {
    path, is_git_repo, git_branch, vec nested_git_repos
});
ffi_from_struct!(DiscoveredProject => FfiDiscoveredProject {
    path, name, git_branch, is_git_repo, last_modified_unix
});
ffi_from_struct!(DirectoryEntry => FfiDirectoryEntry { name, path, is_git_repo });
ffi_from_struct!(DirectoryListingView => FfiDirectoryListing {
    current_path, parent_path, vec entries
});
ffi_bi_struct!(ThinkingOptionSpec <=> FfiThinkingOptionSpec {
    effort, label, description, is_default
});
ffi_bi_struct!(ProviderModelSpec <=> FfiProviderModelSpec {
    id, label, description, is_default, opt default_effort, vec thinking_options, supports_fast_mode
});
ffi_bi_struct!(ProviderModelCatalog <=> FfiProviderModelCatalog {
    provider, vec models, configured_default_model, opt configured_default_effort
});
ffi_from_struct!(TerminalSummary => FfiTerminalSummary |v| {
    terminal_id, cwd, title, cols, rows, created_at_rfc3339: v.created_at.to_rfc3339()
});
ffi_from_struct!(WorkspaceSummary => FfiWorkspaceSummary |v| {
    workspace_id, title, cwd, git_branch, is_worktree, mission_goal, project_root, source_cwd,
    board_revision, is_curated,
    updated_at_rfc3339: v.updated_at.to_rfc3339(),
    archived_at_rfc3339: v.archived_at.map(|ts| ts.to_rfc3339()),
    background
});
ffi_from_struct!(WorkspaceClusterSuggestion => FfiWorkspaceClusterSuggestion {
    target_workspace_id, target_workspace_title, confidence, reason,
    auto_applied, previous_workspace_id
});
ffi_from_struct!(WorkspaceBoardSnapshot => FfiWorkspaceBoardSnapshot |v| {
    workspace_id, content, revision, updated_by,
    updated_at_rfc3339: v.updated_at.to_rfc3339(),
    board_path
});
ffi_from_enum!(WorkspaceEventKind => FfiWorkspaceEventKind {
    PeerJoined, PeerFinished, BoardUpdated, PeerMessage, FileEdited,
    ConflictWarning, ConflictResolved, WorkspaceMerged
});
ffi_from_struct!(WorkspaceEventRecord => FfiWorkspaceEvent |v| {
    seq, workspace_id, agent_id, agent_handle, kind, summary, file_path,
    created_at_rfc3339: v.created_at.to_rfc3339()
});
ffi_from_enum!(WorkspaceOrganizePhase => FfiWorkspaceOrganizePhase { Running, Completed, Failed });
ffi_from_struct!(WorkspaceOrganizeEvent => FfiWorkspaceOrganizeStatus {
    project_root, phase, message, created_workspaces, grouped_agents, summarized_agents
});
ffi_from_enum!(ProviderSubagentStatus => FfiProviderSubagentStatus {
    Running, Completed, Failed, Canceled
});
ffi_from_struct!(ProviderSubagentDescriptor => FfiProviderSubagentDescriptor |v| {
    subagent_id, parent_agent_id, parent_subagent_id, title, subtitle, status,
    created_at_rfc3339: v.created_at.to_rfc3339(),
    updated_at_rfc3339: v.updated_at.to_rfc3339()
});

fn summarize_provider_subagent_payload(payload: &TimelinePayload) -> String {
    match payload {
        TimelinePayload::UserPrompt { text, .. }
        | TimelinePayload::AssistantMessage { text, .. }
        | TimelinePayload::AgentMessage { text, .. } => text.trim().chars().take(280).collect(),
        TimelinePayload::AssistantThinking { text, .. } => {
            format!(
                "Thinking: {}",
                text.trim().chars().take(240).collect::<String>()
            )
        }
        TimelinePayload::ToolCall { detail, .. } => match detail {
            ToolCallDetail::Shell { command, .. } => format!("$ {command}"),
            ToolCallDetail::FileRead { path, .. } => format!("Read {path}"),
            ToolCallDetail::FileEdit { path, .. } => format!("Edit {path}"),
            ToolCallDetail::Search { query, .. } => format!("Search {query}"),
            ToolCallDetail::Subagent { role, .. } => format!("Subagent {role}"),
            ToolCallDetail::Generic { tool_name, .. } => format!("Tool {tool_name}"),
        },
        TimelinePayload::PermissionRequest { title, .. } => format!("Permission: {title}"),
        TimelinePayload::PermissionResolved { decision, .. } => format!("Decision: {decision}"),
        TimelinePayload::QuestionRequest { questions, .. } => questions
            .first()
            .map(|q| q.question.clone())
            .unwrap_or_else(|| "Question requested".into()),
        TimelinePayload::QuestionResolved { .. } => "Answered question".into(),
        TimelinePayload::Notice { message, .. } => message.trim().chars().take(240).collect(),
        TimelinePayload::AgentMessageDeliveryUpdated { status, .. } => {
            format!("Delivery: {status:?}")
        }
        TimelinePayload::StatusChanged { status } => format!("Status: {status:?}"),
    }
}

ffi_from_struct!(ProviderSubagentEvent => FfiProviderSubagentEvent |v| {
    seq, parent_agent_id, subagent_id,
    timestamp_rfc3339: v.timestamp.to_rfc3339(),
    summary_text: summarize_provider_subagent_payload(&v.payload),
});
ffi_from_enum!(ScheduleKind => FfiScheduleKind { Schedule, Heartbeat });
ffi_from_enum!(ScheduleStatus => FfiScheduleStatus { Active, Paused, Completed });
ffi_from_enum!(ScheduleRunStatus => FfiScheduleRunStatus { Running, Succeeded, Failed, Skipped });

impl From<ScheduleSpec> for FfiScheduleSpec {
    fn from(v: ScheduleSpec) -> Self {
        let (cwd, workspace_id, provider, mode, worktree, archive_on_finish, target_agent_id) =
            match v.target {
                ScheduleTarget::NewAgent(cfg) => (
                    Some(cfg.cwd),
                    cfg.workspace_id,
                    Some(cfg.provider.into()),
                    Some(cfg.mode.into()),
                    cfg.worktree,
                    cfg.archive_on_finish,
                    None,
                ),
                ScheduleTarget::ExistingAgent { agent_id } => {
                    (None, None, None, None, false, false, Some(agent_id))
                }
            };
        Self {
            schedule_id: v.schedule_id,
            kind: v.kind.into(),
            name: v.name,
            cron_expr: v.cron_expr,
            timezone: v.timezone,
            prompt: v.prompt,
            status: v.status.into(),
            cwd,
            workspace_id,
            provider,
            mode,
            worktree,
            archive_on_finish,
            target_agent_id,
            max_runs: v.max_runs,
            run_count: v.run_count,
            last_run_at_rfc3339: v.last_run_at.map(|d| d.to_rfc3339()),
            next_run_at_rfc3339: v.next_run_at.map(|d| d.to_rfc3339()),
        }
    }
}

ffi_from_struct!(ScheduleRunRecord => FfiScheduleRunRecord |v| {
    run_id, schedule_id, agent_id, workspace_id, status, summary, error,
    started_at_rfc3339: v.started_at.to_rfc3339(),
    finished_at_rfc3339: v.finished_at.map(|d| d.to_rfc3339())
});
ffi_from_struct!(orbit_protocol::QueuedPromptView => FfiQueuedPrompt |v| {
    queue_id, display_text, vec badges, created_at_rfc3339: v.created_at.to_rfc3339()
});
ffi_from_struct!(orbit_client_core::viewmodel::AgentQueuedPromptView => FfiQueuedPrompt |v| {
    queue_id, display_text, vec badges, created_at_rfc3339: v.created_at.to_rfc3339()
});
ffi_from_struct!(orbit_protocol::AgentWaitingSummary => FfiAgentWaitingSummary {
    timers, subagents, background_tasks, goals
});

impl From<orbit_protocol::ForegroundTurnPhase> for FfiForegroundTurnPhase {
    fn from(v: orbit_protocol::ForegroundTurnPhase) -> Self {
        match v {
            orbit_protocol::ForegroundTurnPhase::Thinking => Self::Thinking,
            orbit_protocol::ForegroundTurnPhase::Working => Self::Working,
            orbit_protocol::ForegroundTurnPhase::Responding => Self::Responding,
            orbit_protocol::ForegroundTurnPhase::Compacting => Self::Compacting,
        }
    }
}

impl From<orbit_protocol::AgentActivityState> for FfiAgentActivityState {
    fn from(v: orbit_protocol::AgentActivityState) -> Self {
        match v {
            orbit_protocol::AgentActivityState::Idle => Self::Idle,
            orbit_protocol::AgentActivityState::Initializing => Self::Initializing,
            orbit_protocol::AgentActivityState::Thinking => Self::Thinking,
            orbit_protocol::AgentActivityState::Working => Self::Working,
            orbit_protocol::AgentActivityState::AwaitingPermission => Self::AwaitingPermission,
            orbit_protocol::AgentActivityState::WaitingForSubagent => Self::WaitingForSubagent,
            orbit_protocol::AgentActivityState::WaitingForBackgroundTask => {
                Self::WaitingForBackgroundTask
            }
            orbit_protocol::AgentActivityState::WaitingForTimer => Self::WaitingForTimer,
            orbit_protocol::AgentActivityState::WaitingForGoal => Self::WaitingForGoal,
            orbit_protocol::AgentActivityState::Error => Self::Error,
            orbit_protocol::AgentActivityState::Closed => Self::Closed,
        }
    }
}

ffi_from_enum!(orbit_protocol::SessionTier => FfiSessionTier {
    Conversation, Subagent, PersonalRouter, Automation
});

impl From<AgentCardView> for FfiAgentCard {
    fn from(v: AgentCardView) -> Self {
        let activity_state = v.effective_activity_state();
        let session_tier = v.session_tier();
        let is_timer_waiting = v.is_timer_waiting();
        let is_async_work_running = v.is_async_work_running();
        let is_session_in_flight = v.is_session_in_flight();
        let attention_label = match v.attention {
            AttentionState::None => None,
            AttentionState::Finished => Some("finished".into()),
            AttentionState::Error => Some("error".into()),
            AttentionState::Permission => Some("permission".into()),
            AttentionState::ManualUnread => Some("manual_unread".into()),
        };
        let is_personal_router = orbit_client_core::personal_agent::is_personal_agent_card(&v);
        Self {
            agent_id: v.agent_id,
            workspace_id: v.workspace_id,
            cwd: v.cwd,
            title: v.title,
            provider: v.provider.into(),
            provider_label: v.provider_label,
            model: v.model,
            effort: v.effort.map(Into::into),
            fast_mode: v.fast_mode,
            mode: v.mode.into(),
            status_label: v.status_label,
            is_running: v.is_running,
            has_background_tasks: v.has_background_tasks,
            has_armed_timers: v.has_armed_timers,
            has_running_subagents: v.has_running_subagents,
            has_pending_async_work: v.has_pending_async_work,
            is_awaiting_permission: v.is_awaiting_permission,
            parent_agent_id: v.parent_agent_id,
            parent_host_id: v.parent_host_id,
            archived_at_rfc3339: v.archived_at_rfc3339,
            handle: v.handle,
            cluster_suggestion: v.cluster_suggestion.map(Into::into),
            worktree_branch: v.worktree_branch,
            task_summary: v.task_summary,
            forked_from_agent_id: v.forked_from_agent_id,
            forked_at_seq: v.forked_at_seq,
            acp_agent_id: v.acp_agent_id,
            attention_label,
            latest_seq: v.latest_seq,
            created_at_rfc3339: v.created_at_rfc3339,
            last_human_prompt_at_rfc3339: v.last_human_prompt_at_rfc3339,
            updated_at_rfc3339: v.updated_at_rfc3339,
            is_pinned: v.is_pinned,
            seen_seq: v.seen_seq,
            is_unread: v.is_unread,
            queued_prompts: ffi_vec(v.queued_prompts),
            labels: v.labels,
            is_personal_router,
            is_foreground_running: v.is_foreground_running,
            is_background_waiting: v.is_background_waiting,
            supports_fast_mode: v.supports_fast_mode,
            waiting_on: v.waiting_on.map(Into::into),
            foreground_started_at_ms: v.foreground_started_at_ms,
            activity_state: Some(activity_state.into()),
            foreground_phase: v.foreground_phase.map(Into::into),
            session_tier: Some(session_tier.into()),
            is_timer_waiting,
            is_async_work_running,
            is_session_in_flight,
        }
    }
}

ffi_from_enum!(orbit_protocol::QuotaProbeStatus => FfiQuotaProbeStatus {
    Ready, Unauthenticated, UnsupportedAuth, Error
});
ffi_from_struct!(QuotaWindow => FfiQuotaWindow |v| {
    label, used_percent, resets_at_rfc3339: v.resets_at.map(|d| d.to_rfc3339()), unknown
});
ffi_from_struct!(ProviderQuotaSnapshot => FfiProviderQuota |v| {
    provider_label: v.provider.display_name().to_string(),
    status: v.effective_status().into(),
    provider, account_slot_id, account_label, vec windows, credits_remaining, error
});
