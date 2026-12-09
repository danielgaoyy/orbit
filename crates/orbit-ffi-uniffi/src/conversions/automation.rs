use orbit_client_core::app_core::HostDetailView;
use orbit_client_core::contract::UpsertArtifactRequest;
use orbit_protocol::{
    ArtifactDetail, ArtifactKind, ArtifactRevisionMeta, ArtifactSummary, ConditionalTimerRecord,
    ConditionalTimerState, GoalControlAction, GoalCriterion, GoalRunRecord, GoalStatus,
    MonitorKind, MonitorStatus, MonitorWatchRecord, TimerCondition, WorkflowKind,
    WorkflowRunRecord, WorkflowRunStatus, WorkflowStepRecord, WorkflowStepStatus,
    WorkspaceScriptInfo, WorkspaceScriptKind, WorkspaceScriptStatus,
};

use crate::*;

impl From<TimerCondition> for FfiTimerCondition {
    fn from(v: TimerCondition) -> Self {
        match v {
            TimerCondition::Never => Self::Never,
            TimerCondition::AnyMessage => Self::AnyMessage,
            TimerCondition::Sender { sender_id } => Self::Sender { sender_id },
            TimerCondition::AllSubagentsSettled => Self::AllSubagentsSettled,
            TimerCondition::AllPeersSettled => Self::AllPeersSettled,
            TimerCondition::FileChanged { path } => Self::FileChanged { path },
        }
    }
}

impl From<ConditionalTimerState> for FfiConditionalTimerState {
    fn from(v: ConditionalTimerState) -> Self {
        match v {
            ConditionalTimerState::Armed => Self::Armed,
            ConditionalTimerState::Fired => Self::Fired,
            ConditionalTimerState::CanceledEarly => Self::CanceledEarly,
            ConditionalTimerState::CanceledManual => Self::CanceledManual,
        }
    }
}

impl From<ConditionalTimerRecord> for FfiConditionalTimerRecord {
    fn from(v: ConditionalTimerRecord) -> Self {
        let condition_label = v.condition.short_label();
        Self {
            timer_id: v.timer_id,
            agent_id: v.agent_id,
            workspace_id: v.workspace_id,
            prompt: v.prompt,
            duration_seconds: v.duration_seconds,
            condition: v.condition.into(),
            condition_label,
            state: v.state.into(),
            created_at_ms: v.created_at_ms,
            fire_at_ms: v.fire_at_ms,
            resolved_at_ms: v.resolved_at_ms,
            resolved_reason: v.resolved_reason,
        }
    }
}

impl From<GoalStatus> for FfiGoalStatus {
    fn from(v: GoalStatus) -> Self {
        match v {
            GoalStatus::Running => Self::Running,
            GoalStatus::Verifying => Self::Verifying,
            GoalStatus::Paused => Self::Paused,
            GoalStatus::Succeeded => Self::Succeeded,
            GoalStatus::Failed => Self::Failed,
            GoalStatus::Canceled => Self::Canceled,
        }
    }
}

impl From<FfiGoalControlAction> for GoalControlAction {
    fn from(v: FfiGoalControlAction) -> Self {
        match v {
            FfiGoalControlAction::Pause => Self::Pause,
            FfiGoalControlAction::Resume => Self::Resume,
            FfiGoalControlAction::Cancel => Self::Cancel,
            FfiGoalControlAction::VerifyNow => Self::VerifyNow,
        }
    }
}

impl From<GoalCriterion> for FfiGoalCriterion {
    fn from(v: GoalCriterion) -> Self {
        Self {
            id: v.id,
            label: v.label,
            passed: v.passed,
        }
    }
}

impl From<GoalRunRecord> for FfiGoalRunRecord {
    fn from(v: GoalRunRecord) -> Self {
        Self {
            goal_id: v.goal_id,
            agent_id: v.agent_id,
            workspace_id: v.workspace_id,
            objective: v.objective,
            criteria: v.criteria.into_iter().map(Into::into).collect(),
            verify_command: v.verify_command,
            max_iterations: v.max_iterations,
            current_iteration: v.current_iteration,
            max_duration_secs: v.max_duration_secs,
            status: v.status.into(),
            last_verify_exit_code: v.last_verify_exit_code,
            last_verify_output: v.last_verify_output,
            consecutive_identical_failures: v.consecutive_identical_failures,
            pause_reason: v.pause_reason,
            paused_by_user: v.paused_by_user,
            active_duration_secs: v.active_duration_secs,
            started_at_ms: v.started_at_ms,
            updated_at_ms: v.updated_at_ms,
            finished_at_ms: v.finished_at_ms,
        }
    }
}

impl From<MonitorKind> for FfiMonitorKind {
    fn from(v: MonitorKind) -> Self {
        match v {
            MonitorKind::CommandStream {
                command,
                args,
                pattern,
            } => Self::CommandStream {
                command,
                args,
                pattern,
            },
            MonitorKind::LogFileTail { path, pattern } => Self::LogFileTail { path, pattern },
            MonitorKind::HttpHealth {
                url,
                expect_status,
                interval_secs,
            } => Self::HttpHealth {
                url,
                expect_status,
                interval_secs,
            },
        }
    }
}

impl From<MonitorStatus> for FfiMonitorStatus {
    fn from(v: MonitorStatus) -> Self {
        match v {
            MonitorStatus::Active => Self::Active,
            MonitorStatus::Paused => Self::Paused,
            MonitorStatus::Triggered => Self::Triggered,
            MonitorStatus::Stopped => Self::Stopped,
            MonitorStatus::Error => Self::Error,
        }
    }
}

impl From<MonitorWatchRecord> for FfiMonitorWatchRecord {
    fn from(v: MonitorWatchRecord) -> Self {
        Self {
            monitor_id: v.monitor_id,
            agent_id: v.agent_id,
            name: v.name,
            kind: v.kind.into(),
            status: v.status.into(),
            match_count: v.match_count,
            last_event_preview: v.last_event_preview,
            last_triggered_at_ms: v.last_triggered_at_ms,
            expires_at_ms: v.expires_at_ms,
            created_at_ms: v.created_at_ms,
        }
    }
}

impl From<WorkflowKind> for FfiWorkflowKind {
    fn from(v: WorkflowKind) -> Self {
        match v {
            WorkflowKind::BatchCsv => Self::BatchCsv,
            WorkflowKind::Dag => Self::Dag,
            WorkflowKind::BestOfN => Self::BestOfN,
        }
    }
}

impl From<WorkflowRunStatus> for FfiWorkflowRunStatus {
    fn from(v: WorkflowRunStatus) -> Self {
        match v {
            WorkflowRunStatus::Pending => Self::Pending,
            WorkflowRunStatus::Running => Self::Running,
            WorkflowRunStatus::Succeeded => Self::Succeeded,
            WorkflowRunStatus::PartialFailure => Self::PartialFailure,
            WorkflowRunStatus::Failed => Self::Failed,
            WorkflowRunStatus::Canceled => Self::Canceled,
        }
    }
}

impl From<WorkflowStepStatus> for FfiWorkflowStepStatus {
    fn from(v: WorkflowStepStatus) -> Self {
        match v {
            WorkflowStepStatus::Pending => Self::Pending,
            WorkflowStepStatus::Running => Self::Running,
            WorkflowStepStatus::Verifying => Self::Verifying,
            WorkflowStepStatus::Succeeded => Self::Succeeded,
            WorkflowStepStatus::Failed => Self::Failed,
            WorkflowStepStatus::Canceled => Self::Canceled,
            WorkflowStepStatus::Skipped => Self::Skipped,
        }
    }
}

impl From<WorkflowStepRecord> for FfiWorkflowStepRecord {
    fn from(v: WorkflowStepRecord) -> Self {
        Self {
            run_id: v.run_id,
            step_id: v.step_id,
            name: v.name,
            status: v.status.into(),
            depends_on: v.depends_on,
            agent_id: v.agent_id,
            worktree_cwd: v.worktree_cwd,
            provider: v.provider.into(),
            model: v.model,
            output_preview: v.output_preview,
            diff_additions: v.diff_additions,
            diff_deletions: v.diff_deletions,
            diff_files: v.diff_files,
            verify_passed: v.verify_passed,
            verify_output: v.verify_output,
            error: v.error,
            is_winner: v.is_winner,
            started_at_ms: v.started_at_ms,
            finished_at_ms: v.finished_at_ms,
        }
    }
}

impl From<WorkflowRunRecord> for FfiWorkflowRunRecord {
    fn from(v: WorkflowRunRecord) -> Self {
        Self {
            run_id: v.run_id,
            name: v.name,
            kind: v.kind.into(),
            workspace_cwd: v.workspace_cwd,
            owner_agent_id: v.owner_agent_id,
            status: v.status.into(),
            max_concurrency: v.max_concurrency,
            verify_command: v.verify_command,
            winner_step_id: v.winner_step_id,
            steps: v.steps.into_iter().map(Into::into).collect(),
            created_at_ms: v.created_at_ms,
            updated_at_ms: v.updated_at_ms,
            finished_at_ms: v.finished_at_ms,
        }
    }
}

impl From<orbit_client_core::app_core::LocalPushRegistration> for FfiPushRegistrationStatus {
    fn from(v: orbit_client_core::app_core::LocalPushRegistration) -> Self {
        Self {
            platform: v.platform,
            token_registered: v.token_registered,
            token_preview: v.token_preview,
            relay_sync_supported: v.relay_sync_supported,
        }
    }
}

impl From<WorkspaceScriptKind> for FfiWorkspaceScriptKind {
    fn from(v: WorkspaceScriptKind) -> Self {
        match v {
            WorkspaceScriptKind::Command => Self::Command,
            WorkspaceScriptKind::Service => Self::Service,
        }
    }
}

impl From<WorkspaceScriptStatus> for FfiWorkspaceScriptStatus {
    fn from(v: WorkspaceScriptStatus) -> Self {
        match v {
            WorkspaceScriptStatus::Stopped => Self::Stopped,
            WorkspaceScriptStatus::Running => Self::Running,
            WorkspaceScriptStatus::Failed => Self::Failed,
        }
    }
}

impl From<WorkspaceScriptInfo> for FfiWorkspaceScriptInfo {
    fn from(v: WorkspaceScriptInfo) -> Self {
        Self {
            workspace_id: v.workspace_id,
            name: v.name,
            command: v.command,
            kind: v.kind.into(),
            status: v.status.into(),
            terminal_id: v.terminal_id,
            port: v.port,
            proxy_url: v.proxy_url,
            last_error: v.last_error,
        }
    }
}

impl From<HostDetailView> for FfiHostDetail {
    fn from(v: HostDetailView) -> Self {
        let mut active_agents = Vec::new();
        let mut archived_agents = Vec::new();
        for a in v.agents {
            if a.background {
                continue;
            }
            if a.archived_at_rfc3339.is_some() {
                archived_agents.push(a.into());
            } else {
                active_agents.push(a.into());
            }
        }
        let mut active_workspaces = Vec::new();
        let mut archived_workspaces = Vec::new();
        for w in v.workspaces {
            if w.background {
                continue;
            }
            if w.archived_at.is_some() {
                archived_workspaces.push(w.into());
            } else {
                active_workspaces.push(w.into());
            }
        }
        Self {
            revision: v.revision,
            host: v.host.into(),
            discovered_projects: v.discovered_projects.into_iter().map(Into::into).collect(),
            directory_listing: v.directory_listing.map(Into::into),
            provider_catalogs: v.provider_catalogs.into_iter().map(Into::into).collect(),
            workspaces: active_workspaces,
            agents: active_agents,
            archived_agents,
            last_created_agent_id: v.last_created_agent_id,
            replaced_optimistic_agents: v.replaced_optimistic_agents,
            quotas: v.quotas.into_iter().map(Into::into).collect(),
            terminals: v.terminals.into_iter().map(Into::into).collect(),
            active_terminal_id: v.active_terminal_id,
            active_terminal_slot: v.active_terminal_slot,
            schedules: v.schedules.into_iter().map(Into::into).collect(),
            provider_subagents: v
                .provider_subagents
                .into_iter()
                .map(|(k, list)| (k, list.into_iter().map(Into::into).collect()))
                .collect(),
            git_repos_by_cwd: v
                .git_repos_by_cwd
                .into_iter()
                .map(|(k, val)| (k, val.into()))
                .collect(),
            workspace_boards: v
                .workspace_boards
                .into_iter()
                .map(|(k, val)| (k, val.into()))
                .collect(),
            workspace_events: v
                .workspace_events
                .into_iter()
                .map(|(k, list)| (k, list.into_iter().map(Into::into).collect()))
                .collect(),
            workspace_organize_status: v
                .workspace_organize_status
                .into_iter()
                .map(|(k, val)| (k, val.into()))
                .collect(),
            acp_agents: v.acp_agents.into_iter().map(Into::into).collect(),
            artifacts: v.artifacts.into_iter().map(Into::into).collect(),
            conditional_timers: v.conditional_timers.into_iter().map(Into::into).collect(),
            goal_runs: v.goal_runs.into_iter().map(Into::into).collect(),
            monitor_watches: v.monitor_watches.into_iter().map(Into::into).collect(),
            workflow_runs: v.workflow_runs.into_iter().map(Into::into).collect(),
            archived_workspaces,
            workspace_scripts: Some(
                v.workspace_scripts
                    .into_iter()
                    .map(|(k, list)| (k, list.into_iter().map(Into::into).collect()))
                    .collect(),
            ),
        }
    }
}

impl From<ArtifactKind> for FfiArtifactKind {
    fn from(v: ArtifactKind) -> Self {
        match v {
            ArtifactKind::Markdown => Self::Markdown,
            ArtifactKind::Html => Self::Html,
            ArtifactKind::Code => Self::Code,
            ArtifactKind::Svg => Self::Svg,
            ArtifactKind::Mermaid => Self::Mermaid,
            ArtifactKind::McpApp => Self::McpApp,
        }
    }
}

impl From<FfiArtifactKind> for ArtifactKind {
    fn from(v: FfiArtifactKind) -> Self {
        match v {
            FfiArtifactKind::Markdown => Self::Markdown,
            FfiArtifactKind::Html => Self::Html,
            FfiArtifactKind::Code => Self::Code,
            FfiArtifactKind::Svg => Self::Svg,
            FfiArtifactKind::Mermaid => Self::Mermaid,
            FfiArtifactKind::McpApp => Self::McpApp,
        }
    }
}

impl From<ArtifactSummary> for FfiArtifactSummary {
    fn from(v: ArtifactSummary) -> Self {
        Self {
            artifact_id: v.artifact_id,
            workspace_id: v.workspace_id,
            agent_id: v.agent_id,
            title: v.title,
            kind: v.kind.into(),
            language: v.language,
            mime_type: v.mime_type,
            resource_uri: v.resource_uri,
            version: v.version,
            byte_len: v.byte_len as u64,
            created_at_rfc3339: v.created_at.to_rfc3339(),
            updated_at_rfc3339: v.updated_at.to_rfc3339(),
        }
    }
}

impl From<ArtifactRevisionMeta> for FfiArtifactRevisionMeta {
    fn from(v: ArtifactRevisionMeta) -> Self {
        Self {
            version: v.version,
            created_at_rfc3339: v.created_at.to_rfc3339(),
            summary_note: v.summary_note,
            byte_len: v.byte_len as u64,
        }
    }
}

impl From<ArtifactDetail> for FfiArtifactDetail {
    fn from(v: ArtifactDetail) -> Self {
        Self {
            summary: v.summary.into(),
            content: v.content,
            revisions: v.revisions.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<FfiUpsertArtifactRequest> for UpsertArtifactRequest {
    fn from(v: FfiUpsertArtifactRequest) -> Self {
        Self {
            host_id: v.host_id,
            artifact_id: v.artifact_id,
            workspace_id: v.workspace_id,
            agent_id: v.agent_id,
            title: v.title,
            kind: v.kind.into(),
            language: v.language,
            mime_type: v.mime_type,
            resource_uri: v.resource_uri,
            mcp_server_name: None,
            content: v.content,
            summary_note: v.summary_note,
        }
    }
}
