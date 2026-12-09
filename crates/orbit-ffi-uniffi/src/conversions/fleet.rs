use orbit_client_core::app_core::{
    AgentCardView, ClientProjectView, DirectoryListingView, FleetOverviewView, HostCardView,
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

use crate::*;

impl From<ClientProjectView> for FfiClientProject {
    fn from(v: ClientProjectView) -> Self {
        Self {
            project_id: v.project_id,
            host_id: v.host_id,
            name: v.name,
            directories: v.directories,
            updated_at_ms: v.updated_at_ms,
        }
    }
}

impl From<HostCardView> for FfiHostCard {
    fn from(v: HostCardView) -> Self {
        Self {
            host_id: v.host_id,
            display_name: v.display_name,
            hostname: v.hostname,
            custom_name: v.custom_name,
            ssh_alias: v.ssh_alias,
            route_mode: v.route_mode.into(),
            remote_daemon_port: v.remote_daemon_port,
            custom_direct_endpoint: v.custom_direct_endpoint,
            via_ssh_tunnel: v.via_ssh_tunnel,
            last_ping_ms: v.last_ping_ms,
            daemon_version: v.daemon_version,
            daemon_protocol_version: v.daemon_protocol_version,
            client_protocol_version: v.client_protocol_version,
            os_arch: v.os_arch,
            daemon_pubkey_b64: v.daemon_pubkey_b64,
            direct_endpoints: v.direct_endpoints,
            relay_url: v.relay_url,
            connection_state: v.connection_state.into(),
            last_error: v.last_error,
            available_providers: v.available_providers.into_iter().map(Into::into).collect(),
            workspace_count: v.workspace_count,
            agent_count: v.agent_count,
            pending_approval_count: v.pending_approval_count,
            supports_server_queue: v.supports_server_queue,
            is_local: v.is_local,
            mesh_participate: v.mesh_participate,
            supports_safe_queue_flush: v.supports_safe_queue_flush,
            board_cas_supported: v.board_cas_supported,
            composer_draft_sync_supported: v.composer_draft_sync_supported,
            supports_rich_side_sessions: v.supports_rich_side_sessions,
        }
    }
}

impl From<FleetOverviewView> for FfiFleetOverview {
    fn from(v: FleetOverviewView) -> Self {
        Self {
            revision: v.revision,
            total_pending_approvals: v.total_pending_approvals,
            hosts: v.hosts.into_iter().map(Into::into).collect(),
            projects: v.projects.into_iter().map(Into::into).collect(),
            project_order: v.project_order,
        }
    }
}

impl From<NestedGitRepo> for FfiNestedGitRepo {
    fn from(v: NestedGitRepo) -> Self {
        Self {
            path: v.path,
            relative_path: v.relative_path,
            name: v.name,
            git_branch: v.git_branch,
        }
    }
}

impl From<GitReposInspectionView> for FfiGitReposInspection {
    fn from(v: GitReposInspectionView) -> Self {
        Self {
            path: v.path,
            is_git_repo: v.is_git_repo,
            git_branch: v.git_branch,
            nested_git_repos: v.nested_git_repos.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<DiscoveredProject> for FfiDiscoveredProject {
    fn from(v: DiscoveredProject) -> Self {
        Self {
            path: v.path,
            name: v.name,
            git_branch: v.git_branch,
            is_git_repo: v.is_git_repo,
            last_modified_unix: v.last_modified_unix,
        }
    }
}

impl From<DirectoryEntry> for FfiDirectoryEntry {
    fn from(v: DirectoryEntry) -> Self {
        Self {
            name: v.name,
            path: v.path,
            is_git_repo: v.is_git_repo,
        }
    }
}

impl From<DirectoryListingView> for FfiDirectoryListing {
    fn from(v: DirectoryListingView) -> Self {
        Self {
            current_path: v.current_path,
            parent_path: v.parent_path,
            entries: v.entries.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<ThinkingOptionSpec> for FfiThinkingOptionSpec {
    fn from(v: ThinkingOptionSpec) -> Self {
        Self {
            effort: v.effort.into(),
            label: v.label,
            description: v.description,
            is_default: v.is_default,
        }
    }
}

impl From<FfiThinkingOptionSpec> for ThinkingOptionSpec {
    fn from(v: FfiThinkingOptionSpec) -> Self {
        Self {
            effort: v.effort.into(),
            label: v.label,
            description: v.description,
            is_default: v.is_default,
        }
    }
}

impl From<ProviderModelSpec> for FfiProviderModelSpec {
    fn from(v: ProviderModelSpec) -> Self {
        Self {
            id: v.id,
            label: v.label,
            description: v.description,
            is_default: v.is_default,
            default_effort: v.default_effort.map(Into::into),
            thinking_options: v.thinking_options.into_iter().map(Into::into).collect(),
            supports_fast_mode: v.supports_fast_mode,
        }
    }
}

impl From<FfiProviderModelSpec> for ProviderModelSpec {
    fn from(v: FfiProviderModelSpec) -> Self {
        Self {
            id: v.id,
            label: v.label,
            description: v.description,
            is_default: v.is_default,
            default_effort: v.default_effort.map(Into::into),
            thinking_options: v.thinking_options.into_iter().map(Into::into).collect(),
            supports_fast_mode: v.supports_fast_mode,
        }
    }
}

impl From<ProviderModelCatalog> for FfiProviderModelCatalog {
    fn from(v: ProviderModelCatalog) -> Self {
        Self {
            provider: v.provider.into(),
            models: v.models.into_iter().map(Into::into).collect(),
            configured_default_model: v.configured_default_model,
            configured_default_effort: v.configured_default_effort.map(Into::into),
        }
    }
}

impl From<FfiProviderModelCatalog> for ProviderModelCatalog {
    fn from(v: FfiProviderModelCatalog) -> Self {
        Self {
            provider: v.provider.into(),
            models: v.models.into_iter().map(Into::into).collect(),
            configured_default_model: v.configured_default_model,
            configured_default_effort: v.configured_default_effort.map(Into::into),
        }
    }
}

impl From<TerminalSummary> for FfiTerminalSummary {
    fn from(v: TerminalSummary) -> Self {
        Self {
            terminal_id: v.terminal_id,
            cwd: v.cwd,
            title: v.title,
            cols: v.cols,
            rows: v.rows,
            created_at_rfc3339: v.created_at.to_rfc3339(),
        }
    }
}

impl From<WorkspaceSummary> for FfiWorkspaceSummary {
    fn from(v: WorkspaceSummary) -> Self {
        Self {
            workspace_id: v.workspace_id,
            title: v.title,
            cwd: v.cwd,
            git_branch: v.git_branch,
            is_worktree: v.is_worktree,
            mission_goal: v.mission_goal,
            project_root: v.project_root,
            source_cwd: v.source_cwd,
            board_revision: v.board_revision,
            is_curated: v.is_curated,
            updated_at_rfc3339: v.updated_at.to_rfc3339(),
            archived_at_rfc3339: v.archived_at.map(|ts| ts.to_rfc3339()),
            background: v.background,
        }
    }
}

impl From<WorkspaceClusterSuggestion> for FfiWorkspaceClusterSuggestion {
    fn from(v: WorkspaceClusterSuggestion) -> Self {
        Self {
            target_workspace_id: v.target_workspace_id,
            target_workspace_title: v.target_workspace_title,
            confidence: v.confidence,
            reason: v.reason,
            auto_applied: v.auto_applied,
            previous_workspace_id: v.previous_workspace_id,
        }
    }
}

impl From<WorkspaceBoardSnapshot> for FfiWorkspaceBoardSnapshot {
    fn from(v: WorkspaceBoardSnapshot) -> Self {
        Self {
            workspace_id: v.workspace_id,
            content: v.content,
            revision: v.revision,
            updated_by: v.updated_by,
            updated_at_rfc3339: v.updated_at.to_rfc3339(),
            board_path: v.board_path,
        }
    }
}

impl From<WorkspaceEventKind> for FfiWorkspaceEventKind {
    fn from(v: WorkspaceEventKind) -> Self {
        match v {
            WorkspaceEventKind::PeerJoined => Self::PeerJoined,
            WorkspaceEventKind::PeerFinished => Self::PeerFinished,
            WorkspaceEventKind::BoardUpdated => Self::BoardUpdated,
            WorkspaceEventKind::PeerMessage => Self::PeerMessage,
            WorkspaceEventKind::FileEdited => Self::FileEdited,
            WorkspaceEventKind::ConflictWarning => Self::ConflictWarning,
            WorkspaceEventKind::WorkspaceMerged => Self::WorkspaceMerged,
        }
    }
}

impl From<WorkspaceEventRecord> for FfiWorkspaceEvent {
    fn from(v: WorkspaceEventRecord) -> Self {
        Self {
            seq: v.seq,
            workspace_id: v.workspace_id,
            agent_id: v.agent_id,
            agent_handle: v.agent_handle,
            kind: v.kind.into(),
            summary: v.summary,
            file_path: v.file_path,
            created_at_rfc3339: v.created_at.to_rfc3339(),
        }
    }
}

impl From<WorkspaceOrganizePhase> for FfiWorkspaceOrganizePhase {
    fn from(v: WorkspaceOrganizePhase) -> Self {
        match v {
            WorkspaceOrganizePhase::Running => Self::Running,
            WorkspaceOrganizePhase::Completed => Self::Completed,
            WorkspaceOrganizePhase::Failed => Self::Failed,
        }
    }
}

impl From<WorkspaceOrganizeEvent> for FfiWorkspaceOrganizeStatus {
    fn from(v: WorkspaceOrganizeEvent) -> Self {
        Self {
            project_root: v.project_root,
            phase: v.phase.into(),
            message: v.message,
            created_workspaces: v.created_workspaces,
            grouped_agents: v.grouped_agents,
            summarized_agents: v.summarized_agents,
        }
    }
}

impl From<ProviderSubagentStatus> for FfiProviderSubagentStatus {
    fn from(v: ProviderSubagentStatus) -> Self {
        match v {
            ProviderSubagentStatus::Running => Self::Running,
            ProviderSubagentStatus::Completed => Self::Completed,
            ProviderSubagentStatus::Failed => Self::Failed,
            ProviderSubagentStatus::Canceled => Self::Canceled,
        }
    }
}

impl From<ProviderSubagentDescriptor> for FfiProviderSubagentDescriptor {
    fn from(v: ProviderSubagentDescriptor) -> Self {
        Self {
            subagent_id: v.subagent_id,
            parent_agent_id: v.parent_agent_id,
            parent_subagent_id: v.parent_subagent_id,
            title: v.title,
            subtitle: v.subtitle,
            status: v.status.into(),
            created_at_rfc3339: v.created_at.to_rfc3339(),
            updated_at_rfc3339: v.updated_at.to_rfc3339(),
        }
    }
}

fn summarize_provider_subagent_payload(payload: &TimelinePayload) -> String {
    match payload {
        TimelinePayload::UserPrompt { text, .. } => text.trim().chars().take(280).collect(),
        TimelinePayload::AssistantThinking { text, .. } => {
            format!(
                "Thinking: {}",
                text.trim().chars().take(240).collect::<String>()
            )
        }
        TimelinePayload::AssistantMessage { text, .. } => text.trim().chars().take(280).collect(),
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
        TimelinePayload::AgentMessage { text, .. } => text.trim().chars().take(280).collect(),
        TimelinePayload::AgentMessageDeliveryUpdated { status, .. } => {
            format!("Delivery: {status:?}")
        }
        TimelinePayload::StatusChanged { status } => format!("Status: {status:?}"),
    }
}

impl From<ProviderSubagentEvent> for FfiProviderSubagentEvent {
    fn from(v: ProviderSubagentEvent) -> Self {
        let summary_text = summarize_provider_subagent_payload(&v.payload);
        Self {
            seq: v.seq,
            parent_agent_id: v.parent_agent_id,
            subagent_id: v.subagent_id,
            timestamp_rfc3339: v.timestamp.to_rfc3339(),
            summary_text,
        }
    }
}

impl From<ScheduleKind> for FfiScheduleKind {
    fn from(v: ScheduleKind) -> Self {
        match v {
            ScheduleKind::Schedule => Self::Schedule,
            ScheduleKind::Heartbeat => Self::Heartbeat,
        }
    }
}

impl From<ScheduleStatus> for FfiScheduleStatus {
    fn from(v: ScheduleStatus) -> Self {
        match v {
            ScheduleStatus::Active => Self::Active,
            ScheduleStatus::Paused => Self::Paused,
            ScheduleStatus::Completed => Self::Completed,
        }
    }
}

impl From<ScheduleRunStatus> for FfiScheduleRunStatus {
    fn from(v: ScheduleRunStatus) -> Self {
        match v {
            ScheduleRunStatus::Running => Self::Running,
            ScheduleRunStatus::Succeeded => Self::Succeeded,
            ScheduleRunStatus::Failed => Self::Failed,
            ScheduleRunStatus::Skipped => Self::Skipped,
        }
    }
}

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

impl From<ScheduleRunRecord> for FfiScheduleRunRecord {
    fn from(v: ScheduleRunRecord) -> Self {
        Self {
            run_id: v.run_id,
            schedule_id: v.schedule_id,
            agent_id: v.agent_id,
            workspace_id: v.workspace_id,
            status: v.status.into(),
            summary: v.summary,
            error: v.error,
            started_at_rfc3339: v.started_at.to_rfc3339(),
            finished_at_rfc3339: v.finished_at.map(|d| d.to_rfc3339()),
        }
    }
}

impl From<orbit_protocol::QueuedPromptView> for FfiQueuedPrompt {
    fn from(q: orbit_protocol::QueuedPromptView) -> Self {
        Self {
            queue_id: q.queue_id,
            display_text: q.display_text,
            badges: q.badges.into_iter().map(Into::into).collect(),
            created_at_rfc3339: q.created_at.to_rfc3339(),
        }
    }
}

impl From<orbit_client_core::viewmodel::AgentQueuedPromptView> for FfiQueuedPrompt {
    fn from(q: orbit_client_core::viewmodel::AgentQueuedPromptView) -> Self {
        Self {
            queue_id: q.queue_id,
            display_text: q.display_text,
            badges: q.badges.into_iter().map(Into::into).collect(),
            created_at_rfc3339: q.created_at.to_rfc3339(),
        }
    }
}

impl From<orbit_protocol::AgentWaitingSummary> for FfiAgentWaitingSummary {
    fn from(v: orbit_protocol::AgentWaitingSummary) -> Self {
        Self {
            timers: v.timers,
            subagents: v.subagents,
            background_tasks: v.background_tasks,
            goals: v.goals,
        }
    }
}

impl From<AgentCardView> for FfiAgentCard {
    fn from(v: AgentCardView) -> Self {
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
            queued_prompts: v.queued_prompts.into_iter().map(Into::into).collect(),
            labels: v.labels,
            is_personal_router,
            is_foreground_running: v.is_foreground_running,
            is_background_waiting: v.is_background_waiting,
            supports_fast_mode: v.supports_fast_mode,
            waiting_on: v.waiting_on.map(Into::into),
            foreground_started_at_ms: v.foreground_started_at_ms,
        }
    }
}

impl From<QuotaWindow> for FfiQuotaWindow {
    fn from(w: QuotaWindow) -> Self {
        Self {
            label: w.label,
            used_percent: w.used_percent,
            resets_at_rfc3339: w.resets_at.map(|d| d.to_rfc3339()),
            unknown: w.unknown,
        }
    }
}

impl From<ProviderQuotaSnapshot> for FfiProviderQuota {
    fn from(s: ProviderQuotaSnapshot) -> Self {
        let provider_label = s.provider.display_name().to_string();
        Self {
            provider: s.provider.into(),
            provider_label,
            account_slot_id: s.account_slot_id,
            account_label: s.account_label,
            windows: s.windows.into_iter().map(Into::into).collect(),
            credits_remaining: s.credits_remaining,
            error: s.error,
        }
    }
}
