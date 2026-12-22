use orbit_client_core::app_core::{HostDetailView, LocalPushRegistration};
use orbit_client_core::contract::UpsertArtifactRequest;
use orbit_protocol::{
    ArtifactDetail, ArtifactKind, ArtifactRevisionMeta, ArtifactSummary, ConditionalTimerRecord,
    ConditionalTimerState, GoalControlAction, GoalCriterion, GoalRunRecord, GoalStatus,
    MonitorKind, MonitorStatus, MonitorWatchRecord, TimerCondition, WorkflowKind,
    WorkflowRunRecord, WorkflowRunStatus, WorkflowStepRecord, WorkflowStepStatus,
    WorkspaceScriptInfo, WorkspaceScriptKind, WorkspaceScriptStatus,
};

use super::{ffi_map_vals, ffi_map_vecs, ffi_vec};
use crate::*;

ffi_from_data_enum!(TimerCondition => FfiTimerCondition {
    Never,
    AnyMessage,
    Sender { sender_id },
    AllSubagentsSettled,
    AllPeersSettled,
    FileChanged { path },
});
ffi_from_enum!(ConditionalTimerState => FfiConditionalTimerState {
    Armed, Fired, CanceledEarly, CanceledManual
});
ffi_from_struct!(ConditionalTimerRecord => FfiConditionalTimerRecord |v| {
    timer_id, agent_id, workspace_id, prompt, duration_seconds,
    condition_label: v.condition.short_label(),
    condition, state, created_at_ms, fire_at_ms, resolved_at_ms, resolved_reason,
});
ffi_from_enum!(GoalStatus => FfiGoalStatus {
    Running, Verifying, Paused, Succeeded, Failed, Canceled
});
ffi_from_enum!(FfiGoalControlAction => GoalControlAction { Pause, Resume, Cancel, VerifyNow });
ffi_from_struct!(GoalCriterion => FfiGoalCriterion { id, label, passed });
ffi_from_struct!(GoalRunRecord => FfiGoalRunRecord {
    goal_id, agent_id, workspace_id, objective, vec criteria, verify_command,
    max_iterations, current_iteration, max_duration_secs, status,
    last_verify_exit_code, last_verify_output, consecutive_identical_failures,
    pause_reason, paused_by_user, active_duration_secs,
    started_at_ms, updated_at_ms, finished_at_ms,
});
ffi_from_data_enum!(MonitorKind => FfiMonitorKind {
    CommandStream { command, args, pattern },
    LogFileTail { path, pattern },
    HttpHealth { url, expect_status, interval_secs },
});
ffi_from_enum!(MonitorStatus => FfiMonitorStatus { Active, Paused, Triggered, Stopped, Error });
ffi_from_struct!(MonitorWatchRecord => FfiMonitorWatchRecord {
    monitor_id, agent_id, name, kind, status, match_count,
    last_event_preview, last_triggered_at_ms, expires_at_ms, created_at_ms,
});
ffi_from_enum!(WorkflowKind => FfiWorkflowKind { BatchCsv, Dag, BestOfN });
ffi_from_enum!(WorkflowRunStatus => FfiWorkflowRunStatus {
    Pending, Running, Succeeded, PartialFailure, Failed, Canceled
});
ffi_from_enum!(WorkflowStepStatus => FfiWorkflowStepStatus {
    Pending, Running, Verifying, Succeeded, Failed, Canceled, Skipped
});
ffi_from_struct!(WorkflowStepRecord => FfiWorkflowStepRecord {
    run_id, step_id, name, status, depends_on, agent_id, worktree_cwd, provider, model,
    output_preview, diff_additions, diff_deletions, diff_files, verify_passed,
    verify_output, error, is_winner, started_at_ms, finished_at_ms,
});
ffi_from_struct!(WorkflowRunRecord => FfiWorkflowRunRecord {
    run_id, name, kind, workspace_cwd, owner_agent_id, status, max_concurrency,
    verify_command, winner_step_id, vec steps, created_at_ms, updated_at_ms, finished_at_ms,
});
ffi_from_struct!(LocalPushRegistration => FfiPushRegistrationStatus {
    platform, token_registered, token_preview, relay_sync_supported
});
ffi_from_enum!(WorkspaceScriptKind => FfiWorkspaceScriptKind { Command, Service });
ffi_from_enum!(WorkspaceScriptStatus => FfiWorkspaceScriptStatus { Stopped, Running, Failed });
ffi_from_struct!(WorkspaceScriptInfo => FfiWorkspaceScriptInfo {
    workspace_id, name, command, kind, status, terminal_id, port, proxy_url, last_error
});

impl From<HostDetailView> for FfiHostDetail {
    fn from(v: HostDetailView) -> Self {
        let (mut agents, mut archived_agents) = (Vec::new(), Vec::new());
        for a in v.agents.into_iter().filter(|a| !a.background) {
            if a.archived_at_rfc3339.is_some() {
                archived_agents.push(a.into());
            } else {
                agents.push(a.into());
            }
        }
        let (mut workspaces, mut archived_workspaces) = (Vec::new(), Vec::new());
        for w in v.workspaces.into_iter().filter(|w| !w.background) {
            if w.archived_at.is_some() {
                archived_workspaces.push(w.into());
            } else {
                workspaces.push(w.into());
            }
        }
        Self {
            revision: v.revision,
            host: v.host.into(),
            discovered_projects: ffi_vec(v.discovered_projects),
            directory_listing: v.directory_listing.map(Into::into),
            provider_catalogs: ffi_vec(v.provider_catalogs),
            workspaces,
            agents,
            archived_agents,
            last_created_agent_id: v.last_created_agent_id,
            replaced_optimistic_agents: v.replaced_optimistic_agents,
            quotas: ffi_vec(v.quotas),
            terminals: ffi_vec(v.terminals),
            active_terminal_id: v.active_terminal_id,
            active_terminal_slot: v.active_terminal_slot,
            schedules: ffi_vec(v.schedules),
            provider_subagents: ffi_map_vecs(v.provider_subagents),
            git_repos_by_cwd: ffi_map_vals(v.git_repos_by_cwd),
            workspace_boards: ffi_map_vals(v.workspace_boards),
            workspace_events: ffi_map_vecs(v.workspace_events),
            workspace_organize_status: ffi_map_vals(v.workspace_organize_status),
            acp_agents: ffi_vec(v.acp_agents),
            artifacts: ffi_vec(v.artifacts),
            conditional_timers: ffi_vec(v.conditional_timers),
            goal_runs: ffi_vec(v.goal_runs),
            monitor_watches: ffi_vec(v.monitor_watches),
            workflow_runs: ffi_vec(v.workflow_runs),
            archived_workspaces,
            workspace_scripts: Some(ffi_map_vecs(v.workspace_scripts)),
            account_slots_snapshot_json: serde_json::to_string(
                &orbit_client_core::contract::AccountSlotsSnapshotView {
                    slots: v.account_slots,
                    capabilities: v.account_capabilities,
                    policy: v.account_failover_policy,
                    active_failovers: v.active_failovers,
                },
            )
            .ok(),
        }
    }
}

ffi_bi_enum!(ArtifactKind <=> FfiArtifactKind { Markdown, Html, Code, Svg, Mermaid, McpApp });
ffi_from_struct!(ArtifactSummary => FfiArtifactSummary |v| {
    artifact_id, workspace_id, agent_id, title, kind, language, mime_type, resource_uri, version,
    byte_len as u64,
    created_at_rfc3339: v.created_at.to_rfc3339(),
    updated_at_rfc3339: v.updated_at.to_rfc3339(),
});
ffi_from_struct!(ArtifactRevisionMeta => FfiArtifactRevisionMeta |v| {
    version,
    created_at_rfc3339: v.created_at.to_rfc3339(),
    summary_note,
    byte_len as u64,
});
ffi_from_struct!(ArtifactDetail => FfiArtifactDetail { summary, content, vec revisions });
ffi_from_struct!(FfiUpsertArtifactRequest => UpsertArtifactRequest {
    host_id, artifact_id, workspace_id, agent_id, title, kind, language, mime_type,
    resource_uri, mcp_server_name: None, content, summary_note,
});
