//! Platform-independent host, conversation and timeline projections.
use crate::contract::GitReposInspectionView;
use crate::render::{
    DiffFileView, RichBlockView, parse_markdown_blocks, parse_unified_diff_capped,
};
use orbit_protocol::*;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HostConnectionState {
    #[default]
    Disconnected,
    ConnectingDirect,
    ConnectingRelay,
    OnlineDirect,
    OnlineRelay,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HostRouteMode {
    #[default]
    Auto,
    SshTunnel,
    DirectOnly,
    RelayOnly,
}

impl HostRouteMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::SshTunnel => "ssh_tunnel",
            Self::DirectOnly => "direct_only",
            Self::RelayOnly => "relay_only",
        }
    }

    pub fn from_opt_str(raw: Option<&str>) -> Self {
        match raw {
            Some("ssh_tunnel") => Self::SshTunnel,
            Some("direct_only") => Self::DirectOnly,
            Some("relay_only") => Self::RelayOnly,
            _ => Self::Auto,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SavedHostProfile {
    pub host_id: String,
    pub hostname: String,
    pub custom_name: Option<String>,
    pub ssh_alias: Option<String>,
    pub route_mode: HostRouteMode,
    pub remote_daemon_port: u16,
    pub custom_direct_endpoint: Option<String>,
    pub daemon_pubkey_b64: String,
    pub direct_endpoints: Vec<String>,
    pub relay_url: Option<String>,
    #[serde(default)]
    pub pairing_secret: String,
    #[serde(default)]
    pub pairing_secret_updated_at_ms: i64,
    #[serde(default = "default_true")]
    pub mesh_participate: bool,
    pub state: HostConnectionState,
}

fn default_true() -> bool {
    true
}

impl SavedHostProfile {
    pub fn effective_display_name(&self) -> String {
        self.effective_display_name_with_fallback(None)
    }

    /// Resolve host display name with strict precedence:
    /// `custom_name` -> `ssh_alias` -> transient `fallback_label` (e.g. same-mesh peer label) -> `hostname`.
    pub fn effective_display_name_with_fallback(&self, fallback_label: Option<&str>) -> String {
        if let Some(ref cn) = self.custom_name
            && !cn.trim().is_empty()
        {
            return cn.trim().to_string();
        }
        if let Some(ref alias) = self.ssh_alias
            && !alias.trim().is_empty()
        {
            return alias.trim().to_string();
        }
        if let Some(lbl) = fallback_label.map(str::trim).filter(|s| !s.is_empty())
            && !lbl.eq_ignore_ascii_case(self.hostname.trim())
            && lbl != self.host_id.trim()
        {
            return lbl.to_string();
        }
        self.hostname.clone()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClientProjectView {
    pub project_id: String,
    pub host_id: String,
    pub name: String,
    pub directories: Vec<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DirectoryListingView {
    pub current_path: String,
    pub parent_path: Option<String>,
    pub entries: Vec<DirectoryEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HostCardView {
    pub host_id: String,
    pub display_name: String,
    pub hostname: String,
    pub custom_name: Option<String>,
    pub ssh_alias: Option<String>,
    pub route_mode: HostRouteMode,
    pub remote_daemon_port: u16,
    pub custom_direct_endpoint: Option<String>,
    pub via_ssh_tunnel: bool,
    pub last_ping_ms: Option<u32>,
    pub daemon_version: Option<String>,
    #[serde(default)]
    pub daemon_protocol_version: Option<u32>,
    #[serde(default)]
    pub client_protocol_version: u32,
    pub os_arch: Option<String>,
    pub daemon_pubkey_b64: String,
    pub direct_endpoints: Vec<String>,
    pub relay_url: Option<String>,
    pub connection_state: HostConnectionState,
    pub last_error: Option<String>,
    pub available_providers: Vec<ProviderKind>,
    pub workspace_count: u32,
    pub agent_count: u32,
    pub pending_approval_count: u32,
    #[serde(default)]
    pub supports_server_queue: bool,
    #[serde(default)]
    pub supports_safe_queue_flush: bool,
    #[serde(default)]
    pub board_cas_supported: bool,
    #[serde(default)]
    pub composer_draft_sync_supported: bool,
    #[serde(default)]
    pub supports_rich_side_sessions: bool,
    #[serde(default)]
    pub supports_cli_install: bool,
    #[serde(default)]
    pub supports_command_kernel_v2: bool,
    #[serde(default)]
    pub is_local: bool,
    #[serde(default = "default_true")]
    pub mesh_participate: bool,
}

impl Default for HostCardView {
    fn default() -> Self {
        Self {
            host_id: String::new(),
            display_name: String::new(),
            hostname: String::new(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::default(),
            remote_daemon_port: 0,
            custom_direct_endpoint: None,
            via_ssh_tunnel: false,
            last_ping_ms: None,
            daemon_version: None,
            daemon_protocol_version: None,
            client_protocol_version: 0,
            os_arch: None,
            daemon_pubkey_b64: String::new(),
            direct_endpoints: Vec::new(),
            relay_url: None,
            connection_state: HostConnectionState::default(),
            last_error: None,
            available_providers: Vec::new(),
            workspace_count: 0,
            agent_count: 0,
            pending_approval_count: 0,
            supports_server_queue: false,
            supports_safe_queue_flush: false,
            board_cas_supported: false,
            composer_draft_sync_supported: false,
            supports_rich_side_sessions: false,
            supports_cli_install: false,
            supports_command_kernel_v2: false,
            is_local: false,
            mesh_participate: true,
        }
    }
}

/// Non-blocking startup status for automatic local Orbit daemon bootstrap on desktop clients.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalBootstrapStatusView {
    /// `"idle"` | `"installing_runtime"` | `"starting_daemon"` | `"connecting"` | `"ready"` | `"failed"`
    pub stage: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default)]
    pub opted_out: bool,
}

impl Default for LocalBootstrapStatusView {
    fn default() -> Self {
        Self {
            stage: "idle".to_string(),
            error: None,
            opted_out: false,
        }
    }
}

/// Live host provider capabilities & authentication readiness returned by `RefreshHostCapabilities`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct HostCapabilitiesSnapshotView {
    pub available_providers: Vec<ProviderKind>,
    pub readiness: Vec<ProviderReadinessInfo>,
}

/// Immediate acknowledgment returned when a one-click CLI install job starts on a host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CliHarnessInstallStartedView {
    pub job_id: String,
    pub harness_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FleetOverviewView {
    pub revision: u64,
    pub total_pending_approvals: u32,
    pub hosts: Vec<HostCardView>,
    pub projects: Vec<ClientProjectView>,
    #[serde(default)]
    pub project_order: Vec<String>,
    #[serde(default)]
    pub local_bootstrap: LocalBootstrapStatusView,
}

/// Projected queued prompt row on `AgentCardView`, distinguishing client-local optimistic
/// projections (`is_optimistic = true`) from daemon-confirmed authoritative rows (`false`) (R5-05).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentQueuedPromptView {
    pub queue_id: String,
    pub display_text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub badges: Vec<PromptBadge>,
    pub created_at: chrono::DateTime<chrono::Utc>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub is_optimistic: bool,
}

impl From<QueuedPromptView> for AgentQueuedPromptView {
    fn from(q: QueuedPromptView) -> Self {
        Self {
            queue_id: q.queue_id,
            display_text: q.display_text,
            badges: q.badges,
            created_at: q.created_at,
            is_optimistic: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentCardView {
    pub agent_id: String,
    pub workspace_id: String,
    pub cwd: String,
    pub title: String,
    pub provider: ProviderKind,
    pub provider_label: String,
    pub model: Option<String>,
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub fast_mode: bool,
    pub mode: SessionMode,
    pub status: AgentStatus,
    /// Canonical session sovereignty tier (`Conversation`, `Subagent`, `PersonalRouter`, `Automation`).
    #[serde(default)]
    pub session_tier: SessionTier,
    /// Canonical single-source-of-truth activity state resolved from `(status, foreground_phase, waiting_on, archived)`.
    #[serde(default)]
    pub activity_state: orbit_protocol::AgentActivityState,
    /// Live foreground execution phase (`Thinking`, `Working`, `Responding`, `Compacting`) while running.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub foreground_phase: Option<orbit_protocol::ForegroundTurnPhase>,
    pub status_label: String,
    pub is_running: bool,
    #[serde(default)]
    pub is_foreground_running: bool,
    #[serde(default)]
    pub is_background_waiting: bool,
    #[serde(default)]
    pub is_timer_waiting: bool,
    #[serde(default)]
    pub is_async_work_running: bool,
    #[serde(default)]
    pub is_session_in_flight: bool,
    #[serde(default)]
    pub supports_fast_mode: bool,
    #[serde(default)]
    pub has_background_tasks: bool,
    #[serde(default)]
    pub has_armed_timers: bool,
    #[serde(default)]
    pub has_running_subagents: bool,
    #[serde(default)]
    pub has_pending_async_work: bool,
    /// Structured daemon-computed counts of active waiting dependencies (timers, subagents,
    /// background tasks, goals). Strictly excludes notification grace windows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waiting_on: Option<orbit_protocol::AgentWaitingSummary>,
    /// Epoch milliseconds when the current foreground execution (`Running` / active wakeup) began,
    /// sourced from `turn_lifecycle.foreground_since_ms`. `None` when idle/waiting/closed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub foreground_started_at_ms: Option<i64>,
    pub is_awaiting_permission: bool,
    pub parent_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_host_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile_id: Option<String>,
    #[serde(default)]
    pub background: bool,
    #[serde(default)]
    pub auto_archive: bool,
    #[serde(default)]
    pub attention: AttentionState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archived_at_rfc3339: Option<String>,
    #[serde(default, skip_serializing_if = "HashMap::is_empty")]
    pub labels: HashMap<String, String>,
    pub latest_seq: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at_rfc3339: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_human_prompt_at_rfc3339: Option<String>,
    pub updated_at_rfc3339: String,
    #[serde(default)]
    pub is_pinned: bool,
    #[serde(default)]
    pub seen_seq: u64,
    #[serde(default)]
    pub read_seq: u64,
    #[serde(default)]
    pub is_unread: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub queued_prompts: Vec<AgentQueuedPromptView>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub rejected_queue_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handle: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cluster_suggestion: Option<WorkspaceClusterSuggestion>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree_branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub forked_from_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub forked_at_seq: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
}

impl AgentCardView {
    /// Resolve canonical session sovereignty tier (`Conversation`, `Subagent`, `PersonalRouter`, `Automation`).
    pub fn session_tier(&self) -> SessionTier {
        resolve_session_tier(
            self.background,
            self.parent_agent_id.as_deref(),
            &self.labels,
        )
    }

    /// True if this session is a managed subagent/helper that must remain hidden from primary conversation lists.
    pub fn is_subagent(&self) -> bool {
        self.session_tier() == SessionTier::Subagent
    }

    /// Resolves the canonical `AgentActivityState` for this card, falling back cleanly for
    /// hand-constructed fixtures or legacy JSON payloads that omitted `activity_state`.
    #[must_use]
    pub fn effective_activity_state(&self) -> orbit_protocol::AgentActivityState {
        if self.activity_state != orbit_protocol::AgentActivityState::Idle {
            return self.activity_state;
        }
        let resolved = orbit_protocol::resolve_agent_activity_state(
            &self.status,
            self.foreground_phase,
            self.waiting_on,
            self.archived_at_rfc3339.is_some(),
        );
        if resolved != orbit_protocol::AgentActivityState::Idle {
            return resolved;
        }
        if self.is_awaiting_permission {
            return orbit_protocol::AgentActivityState::AwaitingPermission;
        }
        if self.is_foreground_running
            || (self.is_running && !self.is_background_waiting && !self.has_background_tasks)
        {
            return orbit_protocol::AgentActivityState::Working;
        }
        if self.has_running_subagents {
            return orbit_protocol::AgentActivityState::WaitingForSubagent;
        }
        if self.has_background_tasks {
            return orbit_protocol::AgentActivityState::WaitingForBackgroundTask;
        }
        if self.has_armed_timers || self.is_background_waiting {
            return orbit_protocol::AgentActivityState::WaitingForTimer;
        }
        orbit_protocol::AgentActivityState::Idle
    }

    /// True when the agent has an armed timer/schedule while not running in the foreground.
    #[must_use]
    pub fn is_timer_waiting(&self) -> bool {
        self.effective_activity_state() == orbit_protocol::AgentActivityState::WaitingForTimer
            || (!self.is_foreground_running && self.has_armed_timers)
    }

    /// True when the agent has active non-timer asynchronous work in flight (running subagents,
    /// blocking background command tasks, cross-host finish subscriptions, active goals, or the
    /// daemon's post-subagent handoff grace window).
    #[must_use]
    pub fn is_async_work_running(&self) -> bool {
        let act = self.effective_activity_state();
        if act.is_active_async_work() {
            return true;
        }
        if act == orbit_protocol::AgentActivityState::WaitingForTimer {
            return false;
        }
        if let Some(w) = self.waiting_on {
            if w.has_non_timer_work() {
                return true;
            }
            if w.is_timer_only() {
                return false;
            }
        }
        if self.has_running_subagents || self.has_background_tasks {
            return true;
        }
        self.has_pending_async_work && !self.has_armed_timers
    }

    /// True while the session is logically still in flight and has NOT settled yet — covering
    /// foreground turns, running subagents, background command tasks, armed timers, active goals,
    /// cross-host finish subscriptions, and the handoff coalescing grace window.
    #[must_use]
    pub fn is_session_in_flight(&self) -> bool {
        if self.archived_at_rfc3339.is_some()
            || matches!(self.status, AgentStatus::Closed | AgentStatus::Error { .. })
        {
            return false;
        }
        let act = self.effective_activity_state();
        act.is_foreground_running()
            || act.is_waiting()
            || self.is_foreground_running
            || self.has_running_subagents
            || self.has_background_tasks
            || self.has_armed_timers
            || self.has_pending_async_work
    }

    /// True if this session is a user-visible primary `Conversation`.
    pub fn is_primary_conversation(&self) -> bool {
        self.session_tier() == SessionTier::Conversation
    }

    /// Router agent ID if this conversation was dispatched by a `PersonalRouter`.
    pub fn routed_by_agent_id(&self) -> Option<&str> {
        self.labels
            .get(LABEL_ROUTED_BY_AGENT)
            .map(String::as_str)
            .filter(|s| !s.trim().is_empty())
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct HostDetailView {
    pub revision: u64,
    pub host: HostCardView,
    pub discovered_projects: Vec<DiscoveredProject>,
    pub directory_listing: Option<DirectoryListingView>,
    pub models_by_provider: HashMap<ProviderKind, Vec<ModelOption>>,
    pub workspaces: Vec<WorkspaceSummary>,
    pub agents: Vec<AgentCardView>,
    pub last_created_agent_id: Option<String>,
    pub replaced_optimistic_agents: HashMap<String, String>,
    pub quotas: Vec<ProviderQuotaSnapshot>,
    #[serde(default)]
    pub provider_catalogs: Vec<ProviderModelCatalog>,
    pub terminals: Vec<TerminalSummary>,
    pub active_terminal_id: Option<String>,
    pub active_terminal_slot: u8,
    #[serde(default)]
    pub profiles: Vec<AgentProfile>,
    #[serde(default)]
    pub schedules: Vec<ScheduleSpec>,
    #[serde(default)]
    pub conditional_timers: Vec<ConditionalTimerRecord>,
    #[serde(default)]
    pub connected_hosts: Vec<ConnectedHostSummary>,
    #[serde(default)]
    pub orchestration_config: OrchestrationConfig,
    #[serde(default)]
    pub orchestration_skills: Vec<OrchestrationSkillInfo>,
    #[serde(default)]
    pub managed_skills: Vec<ManagedSkillRecord>,
    #[serde(default)]
    pub keep_awake_status: Option<KeepAwakeStatus>,
    #[serde(default)]
    pub workspace_scripts: HashMap<String, Vec<WorkspaceScriptInfo>>,
    #[serde(default)]
    pub pending_permissions: Vec<PendingPermissionSummary>,
    #[serde(default)]
    pub provider_subagents: HashMap<String, Vec<ProviderSubagentDescriptor>>,
    #[serde(default)]
    pub git_repos_by_cwd: HashMap<String, GitReposInspectionView>,
    #[serde(default)]
    pub workspace_boards: HashMap<String, WorkspaceBoardSnapshot>,
    #[serde(default)]
    pub workspace_events: HashMap<String, Vec<WorkspaceEventRecord>>,
    #[serde(default)]
    pub workspace_organize_status: HashMap<String, WorkspaceOrganizeEvent>,
    #[serde(default)]
    pub host_sync_state: HostSyncState,
    #[serde(default)]
    pub acp_agents: Vec<AcpAgentAvailability>,
    #[serde(default)]
    pub artifacts: Vec<ArtifactSummary>,
    #[serde(default)]
    pub goal_runs: Vec<GoalRunRecord>,
    #[serde(default)]
    pub monitor_watches: Vec<MonitorWatchRecord>,
    #[serde(default)]
    pub workflow_runs: Vec<WorkflowRunRecord>,
    #[serde(default)]
    pub task_routing_policy: Option<TaskRoutingPolicy>,
    #[serde(default)]
    pub effective_task_routes: Vec<EffectiveTaskRouteView>,
    #[serde(default)]
    pub routing_ready_provider_count: usize,
    #[serde(default)]
    pub routing_distinct_family_count: usize,
    #[serde(default)]
    pub account_slots: Vec<ProviderAccountSlot>,
    #[serde(default)]
    pub account_capabilities: Vec<ProviderMultiAccountCapability>,
    #[serde(default)]
    pub account_failover_policy: AccountFailoverPolicy,
    #[serde(default)]
    pub active_failovers: Vec<ConversationFailoverState>,
    #[serde(default)]
    pub active_account_logins: Vec<AccountLoginSession>,
    #[serde(default)]
    pub provider_readiness: Vec<ProviderReadinessInfo>,
    #[serde(default)]
    pub cli_install_jobs: Vec<CliHarnessInstallJob>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "item_type", rename_all = "snake_case")]
pub enum TimelineItemView {
    UserPrompt {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        message_id: String,
        text: String,
        #[serde(default)]
        display_text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        slash_directive: Option<String>,
        #[serde(default)]
        badges: Vec<PromptBadge>,
        #[serde(default)]
        inferred_badges: Vec<PromptBadge>,
        blocks: Vec<RichBlockView>,
        #[serde(default)]
        timestamp_ms: Option<i64>,
    },
    AssistantThinking {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        item_id: String,
        text: String,
        #[serde(default)]
        timestamp_ms: Option<i64>,
    },
    AssistantMessage {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        item_id: String,
        text: String,
        streaming: bool,
        blocks: Vec<RichBlockView>,
        #[serde(default)]
        timestamp_ms: Option<i64>,
    },
    ToolCall {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        call_id: String,
        status: ToolCallStatus,
        summary_title: String,
        detail: ToolCallDetail,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        background_task: Option<BackgroundTaskInfo>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        step_descriptor: Option<crate::stage::ToolStepDescriptorView>,
        diff_files: Vec<DiffFileView>,
        #[serde(default)]
        timestamp_ms: Option<i64>,
    },
    PermissionRequest {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        request_id: String,
        title: String,
        detail: ToolCallDetail,
        allowed_decisions: Vec<String>,
        resolved_decision: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        guardian_assessment: Option<GuardianAssessment>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        plan_approval: Option<PlanApprovalPayload>,
        #[serde(default)]
        human_only: bool,
        #[serde(default)]
        batch_eligible: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        safety_risk_level: Option<crate::safety::ShellRiskLevel>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        diff_files: Vec<DiffFileView>,
        #[serde(default)]
        timestamp_ms: Option<i64>,
    },
    QuestionRequest {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        request_id: String,
        questions: Vec<QuestionItem>,
        resolved_answers: Option<Vec<Vec<String>>>,
        #[serde(default)]
        timestamp_ms: Option<i64>,
    },
    Notice {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        level: String,
        message: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        retry: Option<orbit_protocol::RetryNoticeView>,
        #[serde(default)]
        timestamp_ms: Option<i64>,
    },
    AgentMessage {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        message_id: String,
        kind: AgentMessageKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_agent_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_host_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        event: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        display_source_agent_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        display_source_host_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        display_source_title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        display_event: Option<String>,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        permission_context: Option<PermissionCheckpointRef>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        delivery_status: Option<AgentMessageDeliveryStatus>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        delivery_turn_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        blocking_turn_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queued_at_ms: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        dispatched_at_ms: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        settled_at_ms: Option<i64>,
        #[serde(default)]
        visibility: crate::stage::AgentMessageVisibility,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        clean_text: Option<String>,
        blocks: Vec<RichBlockView>,
        #[serde(default)]
        timestamp_ms: Option<i64>,
    },
}

impl TimelineItemView {
    /// Returns the timeline sequence number of this item (`0` when synthetic/unset).
    pub fn seq(&self) -> u64 {
        match self {
            Self::UserPrompt { seq, .. }
            | Self::AssistantThinking { seq, .. }
            | Self::AssistantMessage { seq, .. }
            | Self::ToolCall { seq, .. }
            | Self::PermissionRequest { seq, .. }
            | Self::QuestionRequest { seq, .. }
            | Self::Notice { seq, .. }
            | Self::AgentMessage { seq, .. } => *seq,
        }
    }

    /// Returns the authoritative daemon/driver `turn_id` associated with this timeline item,
    /// if present (R8-02).
    pub fn turn_id(&self) -> Option<&str> {
        let tid = match self {
            Self::UserPrompt { turn_id, .. }
            | Self::AssistantThinking { turn_id, .. }
            | Self::AssistantMessage { turn_id, .. }
            | Self::ToolCall { turn_id, .. }
            | Self::PermissionRequest { turn_id, .. }
            | Self::QuestionRequest { turn_id, .. }
            | Self::Notice { turn_id, .. }
            | Self::AgentMessage { turn_id, .. } => turn_id.as_deref(),
        };
        tid.map(str::trim).filter(|s| !s.is_empty())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AskSideQuestionRequest {
    pub host_id: String,
    #[serde(default)]
    pub agent_id: Option<String>,
    pub cwd: String,
    pub provider: ProviderKind,
    #[serde(default)]
    pub acp_agent_id: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub fast_mode: Option<bool>,
    pub question: String,
    #[serde(default)]
    pub context_summary: String,
    #[serde(default)]
    pub attachments: Vec<SideQuestionAttachment>,
    #[serde(default)]
    pub quotes: Vec<SideQuestionQuote>,
    #[serde(default)]
    pub force_fresh_fork: bool,
    #[serde(default)]
    pub entry_id: Option<String>,
    #[serde(default)]
    pub thread_key: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WarmSideSessionRequest {
    pub host_id: String,
    #[serde(default)]
    pub agent_id: Option<String>,
    pub cwd: String,
    pub provider: ProviderKind,
    #[serde(default)]
    pub acp_agent_id: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub fast_mode: Option<bool>,
    #[serde(default)]
    pub thread_key: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WarmSideSessionResultView {
    pub scope_key: String,
    pub strategy: SideQuestionContextStrategy,
    pub synced_parent_seq: u64,
    pub warm: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PromoteSideQuestionRequest {
    pub host_id: String,
    #[serde(default)]
    pub agent_id: Option<String>,
    pub cwd: String,
    #[serde(default)]
    pub target: ForkTarget,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub initial_prompt: Option<String>,
    #[serde(default)]
    pub thread_key: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SideQuestionEntryView {
    pub entry_id: String,
    pub seq: u64,
    pub question: String,
    #[serde(default)]
    pub attachments: Vec<SideQuestionAttachment>,
    #[serde(default)]
    pub quotes: Vec<SideQuestionQuote>,
    #[serde(default)]
    pub answer: String,
    #[serde(default)]
    pub blocks: Vec<RichBlockView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thinking: Option<String>,
    #[serde(default)]
    pub steps: Vec<SideQuestionStepRecord>,
    #[serde(default)]
    pub write_blocks: Vec<SideQuestionWriteBlockNotice>,
    #[serde(default)]
    pub status: SideQuestionEntryStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub provider: ProviderKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    pub provider_label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default)]
    pub strategy: SideQuestionContextStrategy,
    #[serde(default)]
    pub synced_parent_seq: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<SideQuestionUsage>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SideQuestionThreadView {
    pub side_thread_id: String,
    pub scope_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_agent_id: Option<String>,
    pub cwd: String,
    pub provider: ProviderKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub strategy: SideQuestionContextStrategy,
    #[serde(default)]
    pub synced_parent_seq: u64,
    #[serde(default)]
    pub parent_latest_seq: u64,
    #[serde(default)]
    pub warm: bool,
    #[serde(default)]
    pub entries: Vec<SideQuestionEntryView>,
    pub updated_at_ms: i64,
}

pub fn project_side_question_thread(snap: SideQuestionThreadSnapshot) -> SideQuestionThreadView {
    let entries = snap
        .entries
        .into_iter()
        .map(|e| {
            let streaming = e.status == SideQuestionEntryStatus::Streaming;
            let blocks = if e.answer.trim().is_empty() {
                Vec::new()
            } else {
                parse_markdown_blocks(&e.answer, streaming)
            };
            SideQuestionEntryView {
                entry_id: e.entry_id,
                seq: e.seq,
                question: e.question,
                attachments: e.attachments,
                quotes: e.quotes,
                answer: e.answer,
                blocks,
                thinking: e.thinking,
                steps: e.steps,
                write_blocks: e.write_blocks,
                status: e.status,
                error: e.error,
                provider: e.provider,
                acp_agent_id: e.acp_agent_id,
                provider_label: e.provider_label,
                model: e.model,
                strategy: e.strategy,
                synced_parent_seq: e.synced_parent_seq,
                usage: e.usage,
                created_at_ms: e.created_at_ms,
                updated_at_ms: e.updated_at_ms,
            }
        })
        .collect();
    SideQuestionThreadView {
        side_thread_id: snap.side_thread_id,
        scope_key: snap.scope_key,
        parent_agent_id: snap.parent_agent_id,
        cwd: snap.cwd,
        provider: snap.provider,
        acp_agent_id: snap.acp_agent_id,
        model: snap.model,
        effort: snap.effort,
        strategy: snap.strategy,
        synced_parent_seq: snap.synced_parent_seq,
        parent_latest_seq: snap.parent_latest_seq,
        warm: snap.warm,
        entries,
        updated_at_ms: snap.updated_at_ms,
    }
}

pub(crate) fn collapse_forward_slashes(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_slash = false;
    for ch in raw.chars() {
        if ch == '/' {
            if !prev_slash {
                out.push('/');
                prev_slash = true;
            }
        } else {
            out.push(ch);
            prev_slash = false;
        }
    }
    out
}

pub(crate) fn normalize_cwd_trim(raw: &str) -> String {
    if raw.trim().is_empty() {
        return String::new();
    }
    if raw == "~" {
        return "~".to_string();
    }
    if raw == "/" {
        return "/".to_string();
    }

    // Windows verbatim UNC (`\\?\UNC\server\share\...` or `//?/UNC/server/share/...`)
    if let Some(after_verbatim) = raw
        .strip_prefix("\\\\?\\")
        .or_else(|| raw.strip_prefix("//?/"))
        && after_verbatim.len() >= 4
        && after_verbatim.is_char_boundary(4)
    {
        let unc_tag = &after_verbatim[..4];
        if unc_tag.eq_ignore_ascii_case("UNC\\") || unc_tag.eq_ignore_ascii_case("UNC/") {
            let rest = collapse_forward_slashes(&after_verbatim[4..].replace('\\', "/"));
            let clean = rest.trim_matches('/');
            return if clean.is_empty() {
                "//".to_string()
            } else {
                format!("//{clean}")
            };
        }
    }

    // Strip Windows verbatim drive prefix (`\\?\C:\...`, `\??\C:\...`, `//?/C:/...`)
    let s = if raw.len() >= 6
        && (raw.starts_with("\\\\?\\") || raw.starts_with("\\??\\") || raw.starts_with("//?/"))
        && raw.as_bytes()[4].is_ascii_alphabetic()
        && raw.as_bytes()[5] == b':'
    {
        &raw[4..]
    } else {
        raw
    };

    let bytes = s.as_bytes();
    let is_unc = (s.starts_with("\\\\") || s.starts_with("//"))
        && bytes.len() >= 3
        && bytes[2] != b'/'
        && bytes[2] != b'\\';
    if is_unc {
        let slashed = s.replace('\\', "/");
        let rest = collapse_forward_slashes(&slashed[2..]);
        let clean = rest.trim_end_matches('/');
        return if clean.is_empty() {
            "//".to_string()
        } else {
            format!("//{clean}")
        };
    }

    let is_win_drive = bytes.len() >= 2
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes.len() == 2 || bytes[2] == b'\\' || bytes[2] == b'/');
    if is_win_drive {
        let drive = (bytes[0] as char).to_ascii_uppercase();
        if s.len() == 2 {
            return format!("{drive}:/");
        }
        let slashed = s[2..].replace('\\', "/");
        let rest = collapse_forward_slashes(&slashed);
        let clean = rest.trim_end_matches('/');
        return if clean.is_empty() {
            format!("{drive}:/")
        } else {
            format!("{drive}:{clean}")
        };
    }

    if s.starts_with("~\\") {
        let slashed = collapse_forward_slashes(&s.replace('\\', "/"));
        return if slashed == "~/" {
            "~".to_string()
        } else {
            slashed.trim_end_matches('/').to_string()
        };
    }

    s.trim_end_matches('/').to_string()
}

pub(crate) fn cwd_paths_equivalent(stored_cwd: &str, query_cwd: &str) -> bool {
    let a = normalize_cwd_trim(stored_cwd);
    let b = normalize_cwd_trim(query_cwd);
    if a == b {
        return true;
    }
    if let Some(rel) = b.strip_prefix("~/") {
        let suffix = format!("/{rel}");
        if a.ends_with(&suffix) {
            return true;
        }
    }
    if let Some(rel) = a.strip_prefix("~/") {
        let suffix = format!("/{rel}");
        if b.ends_with(&suffix) {
            return true;
        }
    }
    false
}

/// Collapses consecutive `/` characters into a single `/` without trimming spaces or touching `\`.
#[cfg(all(feature = "native", test))]
fn collapse_slashes(raw: &str) -> String {
    collapse_forward_slashes(raw)
}

/// Normalizes a filesystem path for strict Git cache lookups WITHOUT calling `.trim()`:
/// - Preserves significant leading/trailing spaces in legal POSIX directory names
///   (e.g. `/tmp/project` vs `/tmp/project ` remain distinct).
/// - Preserves POSIX literal backslashes (`team\project` vs `team/project`).
/// - Normalizes Windows UNC paths (`\\server\share\p` and `//server/share/p` -> `//server/share/p`)
///   idempotently.
/// - Preserves Windows drive roots (`C:\` and `C:/` -> `C:/`) distinct from drive-relative `C:`.
#[cfg(all(feature = "native", test))]
fn normalize_git_cache_path(raw: &str) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let bytes = raw.as_bytes();
    let is_unc = (raw.starts_with("\\\\") || raw.starts_with("//"))
        && bytes.len() >= 3
        && bytes[2] != b'/'
        && bytes[2] != b'\\';
    let is_win_drive = bytes.len() >= 2
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes.len() == 2 || bytes[2] == b'\\' || bytes[2] == b'/');

    if is_unc {
        let slashed = raw.replace('\\', "/");
        let rest = collapse_slashes(&slashed[2..]);
        let trimmed = rest.trim_end_matches('/');
        if trimmed.is_empty() {
            "//".to_string()
        } else {
            format!("//{trimmed}")
        }
    } else if is_win_drive {
        let slashed = raw.replace('\\', "/");
        let drive_prefix = &slashed[..2];
        if slashed.len() == 2 {
            return drive_prefix.to_string();
        }
        let rest = collapse_slashes(&slashed[2..]);
        if rest == "/" {
            format!("{drive_prefix}/")
        } else {
            let trimmed = rest.trim_end_matches('/');
            format!("{drive_prefix}{trimmed}")
        }
    } else {
        let collapsed = collapse_slashes(raw);
        if collapsed == "/" {
            "/".to_string()
        } else {
            collapsed.trim_end_matches('/').to_string()
        }
    }
}

/// Strict path equivalence for Git diff/status cache lookups.
///
/// Unlike display-oriented `cwd_paths_equivalent`, this NEVER fuzzy-matches `~/rel` against an
/// arbitrary absolute path ending in `/rel` (which would falsely equate daemon `~/project` with
/// `/home/worker/project`) and NEVER trims significant filesystem spaces (such as `/tmp/project `).
/// Leading `~` is expanded ONLY when `authoritative_home_dir` for that host is explicitly known.
/// POSIX literal backslashes (`team\project`) are preserved verbatim.
#[cfg(all(feature = "native", test))]
pub(crate) fn git_cache_paths_equivalent(
    stored_cwd: &str,
    query_cwd: &str,
    authoritative_home_dir: Option<&str>,
) -> bool {
    let a = normalize_git_cache_path(stored_cwd);
    let b = normalize_git_cache_path(query_cwd);
    if a.is_empty() || b.is_empty() {
        return false;
    }
    if a == b {
        return true;
    }
    let Some(home) = authoritative_home_dir
        .map(normalize_git_cache_path)
        .filter(|h| !h.is_empty() && h != "~")
    else {
        return false;
    };
    let expand = |p: &str| -> String {
        if p == "~" {
            home.clone()
        } else if let Some(rel) = p.strip_prefix("~/") {
            if home == "/" {
                format!("/{rel}")
            } else {
                format!("{home}/{rel}")
            }
        } else {
            p.to_string()
        }
    };
    normalize_git_cache_path(&expand(&a)) == normalize_git_cache_path(&expand(&b))
}

pub(crate) fn truncate_utf8_prefix(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_string()
}

pub(crate) fn truncate_utf8_tail(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_string();
    }
    let mut start = text.len().saturating_sub(max_bytes);
    while start < text.len() && !text.is_char_boundary(start) {
        start += 1;
    }
    text[start..].to_string()
}

pub(crate) fn strip_segment_scope(id: &str) -> &str {
    id.split_once("@s").map(|(base, _)| base).unwrap_or(id)
}

pub(crate) fn is_legacy_shared_item_id(raw_id: &str) -> bool {
    matches!(
        raw_id,
        "agy_msg_default" | "agy_thought_default" | "codex_msg" | "codex_rsn" | "item"
    )
}

pub(crate) fn is_pending_optimistic_prompt(ev: &TimelineEvent) -> bool {
    ev.seq == 0 && matches!(ev.payload, TimelinePayload::UserPrompt { .. })
}

pub(crate) fn coalesce_timeline_slice(events: &[TimelineEvent]) -> Vec<TimelineEvent> {
    let mut coalesced = Vec::with_capacity(events.len());
    for ev in events {
        coalesce_or_push_timeline(&mut coalesced, ev.clone());
    }
    coalesced
}

pub(crate) trait TimelineEventSlot: Sized {
    fn as_event(&self) -> &TimelineEvent;
    fn as_event_mut(&mut self) -> &mut TimelineEvent;
    fn from_event(ev: TimelineEvent) -> Self;
}

impl TimelineEventSlot for TimelineEvent {
    #[inline]
    fn as_event(&self) -> &TimelineEvent {
        self
    }

    #[inline]
    fn as_event_mut(&mut self) -> &mut TimelineEvent {
        self
    }

    #[inline]
    fn from_event(ev: TimelineEvent) -> Self {
        ev
    }
}

impl TimelineEventSlot for std::sync::Arc<TimelineEvent> {
    #[inline]
    fn as_event(&self) -> &TimelineEvent {
        self
    }

    #[inline]
    fn as_event_mut(&mut self) -> &mut TimelineEvent {
        std::sync::Arc::make_mut(self)
    }

    #[inline]
    fn from_event(ev: TimelineEvent) -> Self {
        std::sync::Arc::new(ev)
    }
}

pub(crate) fn coalesce_or_push_timeline(
    list: &mut Vec<TimelineEvent>,
    incoming: TimelineEvent,
) -> usize {
    coalesce_or_push_timeline_slot(list, incoming)
}

#[cfg(feature = "native")]
pub(crate) fn coalesce_or_push_timeline_arc(
    list: &mut Vec<std::sync::Arc<TimelineEvent>>,
    incoming: TimelineEvent,
) -> usize {
    coalesce_or_push_timeline_slot(list, incoming)
}

fn coalesce_or_push_timeline_slot<T: TimelineEventSlot>(
    list: &mut Vec<T>,
    mut incoming: TimelineEvent,
) -> usize {
    let active_end = list
        .iter()
        .position(|ev| is_pending_optimistic_prompt(ev.as_event()))
        .unwrap_or(list.len());
    let precedes_incoming =
        |ev: &TimelineEvent| -> bool { ev.seq > 0 && (incoming.seq == 0 || ev.seq < incoming.seq) };

    let turn_start_idx = list[..active_end]
        .iter()
        .rposition(|ev| {
            let ev = ev.as_event();
            precedes_incoming(ev)
                && matches!(
                    ev.payload,
                    TimelinePayload::UserPrompt { .. } | TimelinePayload::AgentMessage { .. }
                )
        })
        .map(|i| i + 1)
        .unwrap_or(0);

    let seg_start_idx = list[..active_end]
        .iter()
        .rposition(|ev| {
            let ev = ev.as_event();
            precedes_incoming(ev)
                && matches!(
                    ev.payload,
                    TimelinePayload::UserPrompt { .. }
                        | TimelinePayload::AgentMessage { .. }
                        | TimelinePayload::ToolCall { .. }
                )
        })
        .map(|i| i + 1)
        .unwrap_or(0);

    let seg_boundary_seq = if seg_start_idx > 0 {
        list[seg_start_idx - 1].as_event().seq
    } else {
        0
    };

    match &mut incoming.payload {
        TimelinePayload::UserPrompt {
            text: inc_text,
            message_id: inc_mid,
            ..
        } => {
            if incoming.seq > 0 {
                // Replace optimistic `seq == 0` UserPrompt with matching message_id first, then text,
                // keeping strictly monotonic `seq` ordering (never leaving a committed prompt after
                // an earlier orphaned `seq == 0` local entry or higher-seq events).
                let matched_idx = (!inc_mid.is_empty())
                    .then(|| {
                        list.iter().position(|ev| {
                            let ev = ev.as_event();
                            ev.seq == 0
                                && matches!(
                                    &ev.payload,
                                    TimelinePayload::UserPrompt { message_id, .. } if message_id == inc_mid
                                )
                        })
                    })
                    .flatten()
                    .or_else(|| {
                        list.iter().position(|ev| {
                            let ev = ev.as_event();
                            ev.seq == 0
                                && matches!(
                                    &ev.payload,
                                    TimelinePayload::UserPrompt { text, .. } if text.trim() == inc_text.trim()
                                )
                        })
                    });
                if let Some(idx) = matched_idx {
                    let preceding_needs_reorder =
                        list[..idx].iter().any(|ev| ev.as_event().seq == 0);
                    if preceding_needs_reorder {
                        list.remove(idx);
                        let insert_idx = list
                            .iter()
                            .position(|ev| ev.as_event().seq == 0)
                            .unwrap_or(list.len());
                        list.insert(insert_idx, T::from_event(incoming));
                        return insert_idx;
                    }
                    list[idx] = T::from_event(incoming);
                    return idx;
                }
            }
            if !inc_mid.is_empty()
                && let Some((idx, dup_slot)) = list.iter_mut().enumerate().find(|(_, ev)| {
                    matches!(
                        &ev.as_event().payload,
                        TimelinePayload::UserPrompt { message_id, .. } if message_id == inc_mid
                    )
                })
            {
                *dup_slot = T::from_event(incoming);
                return idx;
            }
        }
        TimelinePayload::AssistantMessage {
            item_id,
            text,
            streaming,
        } if !item_id.is_empty() => {
            let raw_id = strip_segment_scope(item_id).to_string();
            if is_legacy_shared_item_id(&raw_id) {
                let effective_id = format!("{raw_id}@s{seg_boundary_seq}");
                *item_id = effective_id.clone();

                if let Some((rel_idx, prev)) = list[seg_start_idx..active_end]
                    .iter_mut()
                    .enumerate()
                    .rev()
                    .find(|(_, prev_ev)| {
                        matches!(
                            &prev_ev.as_event().payload,
                            TimelinePayload::AssistantMessage { item_id: existing_id, .. }
                                if existing_id == &effective_id
                        )
                    })
                {
                    *prev = T::from_event(incoming);
                    return seg_start_idx + rel_idx;
                }
            } else {
                *item_id = raw_id.clone();
                if let Some((idx, prev)) =
                    list[..active_end]
                        .iter_mut()
                        .enumerate()
                        .rev()
                        .find(|(_, prev_ev)| {
                            matches!(
                                &prev_ev.as_event().payload,
                                TimelinePayload::AssistantMessage { item_id: existing_id, .. }
                                    if strip_segment_scope(existing_id) == raw_id
                            )
                        })
                {
                    if idx >= seg_start_idx {
                        *prev = T::from_event(incoming);
                    } else {
                        let prev_seq = prev.as_event().seq;
                        if incoming.seq == 0 || prev_seq == 0 || incoming.seq >= prev_seq {
                            let prev_ev = prev.as_event_mut();
                            if let TimelinePayload::AssistantMessage {
                                text: prev_text,
                                streaming: prev_streaming,
                                ..
                            } = &mut prev_ev.payload
                            {
                                // Cross-segment / cross-turn in-place update: preserve original slot
                                // before any later UserPrompt/ToolCall and settle streaming cleanly.
                                if !text.is_empty() || prev_text.is_empty() {
                                    *prev_text = std::mem::take(text);
                                }
                                *prev_streaming = if idx < turn_start_idx {
                                    false
                                } else {
                                    *streaming
                                };
                            }
                        }
                    }
                    return idx;
                }
            }
        }
        TimelinePayload::AssistantThinking { item_id, text } if !item_id.is_empty() => {
            let raw_id = strip_segment_scope(item_id).to_string();
            if is_legacy_shared_item_id(&raw_id) {
                let effective_id = format!("{raw_id}@s{seg_boundary_seq}");
                *item_id = effective_id.clone();

                if let Some((rel_idx, prev)) = list[seg_start_idx..active_end]
                    .iter_mut()
                    .enumerate()
                    .rev()
                    .find(|(_, prev_ev)| {
                        matches!(
                            &prev_ev.as_event().payload,
                            TimelinePayload::AssistantThinking { item_id: existing_id, .. }
                                if existing_id == &effective_id
                        )
                    })
                {
                    *prev = T::from_event(incoming);
                    return seg_start_idx + rel_idx;
                }
            } else {
                *item_id = raw_id.clone();
                if let Some((idx, prev)) =
                    list[..active_end]
                        .iter_mut()
                        .enumerate()
                        .rev()
                        .find(|(_, prev_ev)| {
                            matches!(
                                &prev_ev.as_event().payload,
                                TimelinePayload::AssistantThinking { item_id: existing_id, .. }
                                    if strip_segment_scope(existing_id) == raw_id
                            )
                        })
                {
                    if idx >= seg_start_idx {
                        *prev = T::from_event(incoming);
                    } else {
                        let prev_seq = prev.as_event().seq;
                        if incoming.seq == 0 || prev_seq == 0 || incoming.seq >= prev_seq {
                            let prev_ev = prev.as_event_mut();
                            if let TimelinePayload::AssistantThinking {
                                text: prev_text, ..
                            } = &mut prev_ev.payload
                                && (!text.is_empty() || prev_text.is_empty())
                            {
                                *prev_text = std::mem::take(text);
                            }
                        }
                    }
                    return idx;
                }
            }
        }
        TimelinePayload::ToolCall { call_id, .. } if !call_id.is_empty() => {
            let target_call_id = call_id.clone();
            if let Some((rel_idx, prev)) = list[turn_start_idx..active_end]
                .iter_mut()
                .enumerate()
                .rev()
                .find(|(_, prev_ev)| {
                    matches!(
                        &prev_ev.as_event().payload,
                        TimelinePayload::ToolCall { call_id: existing_id, .. }
                            if existing_id == &target_call_id
                    )
                })
            {
                let prev_ev = prev.as_event();
                let preserved_ts = if prev_ev.timestamp <= incoming.timestamp {
                    prev_ev.timestamp
                } else {
                    incoming.timestamp
                };
                incoming.payload = orbit_protocol::merge_tool_call_payload(
                    prev_ev.payload.clone(),
                    incoming.payload,
                );
                incoming.timestamp = preserved_ts;
                *prev = T::from_event(incoming);
                return turn_start_idx + rel_idx;
            }
        }
        _ => {}
    }

    if incoming.seq > 0 {
        if let Some((idx, same_seq)) = list
            .iter_mut()
            .enumerate()
            .find(|(_, e)| e.as_event().seq == incoming.seq)
        {
            *same_seq = T::from_event(incoming);
            return idx;
        }
        if let Some(insert_idx) = list.iter().position(|ev| ev.as_event().seq == 0) {
            list.insert(insert_idx, T::from_event(incoming));
            return insert_idx;
        }
    }
    list.push(T::from_event(incoming));
    list.len() - 1
}

#[derive(Debug, Clone, Default)]
pub(crate) struct AgentMessageDeliveryFold {
    pub(crate) delivery_status: Option<AgentMessageDeliveryStatus>,
    pub(crate) delivery_turn_id: Option<String>,
    pub(crate) blocking_turn_id: Option<String>,
    pub(crate) blocking_turn_cleared: bool,
    pub(crate) queued_at_ms: Option<i64>,
    pub(crate) dispatched_at_ms: Option<i64>,
    pub(crate) settled_at_ms: Option<i64>,
}

pub(crate) fn delivery_status_rank(status: AgentMessageDeliveryStatus) -> u8 {
    match status {
        AgentMessageDeliveryStatus::Queued => 0,
        AgentMessageDeliveryStatus::Dispatched => 1,
        AgentMessageDeliveryStatus::Settled | AgentMessageDeliveryStatus::Dropped => 2,
    }
}

pub(crate) fn collect_delivery_updates<E: std::borrow::Borrow<TimelineEvent>>(
    events: &[E],
) -> HashMap<String, AgentMessageDeliveryFold> {
    let mut map: HashMap<String, AgentMessageDeliveryFold> = HashMap::new();
    for ev in events {
        let ev = ev.borrow();
        match &ev.payload {
            TimelinePayload::AgentMessage {
                message_id,
                delivery_status,
                delivery_turn_id,
                blocking_turn_id,
                queued_at_ms,
                dispatched_at_ms,
                settled_at_ms,
                ..
            } => {
                let entry = map.entry(message_id.clone()).or_default();
                if let Some(st) = delivery_status
                    && entry
                        .delivery_status
                        .is_none_or(|prev| delivery_status_rank(*st) > delivery_status_rank(prev))
                {
                    entry.delivery_status = Some(*st);
                }
                if entry.delivery_turn_id.is_none() && delivery_turn_id.is_some() {
                    entry.delivery_turn_id = delivery_turn_id.clone();
                }
                if matches!(
                    delivery_status,
                    Some(
                        AgentMessageDeliveryStatus::Dispatched
                            | AgentMessageDeliveryStatus::Settled
                            | AgentMessageDeliveryStatus::Dropped
                    )
                ) {
                    entry.blocking_turn_id = None;
                    entry.blocking_turn_cleared = true;
                } else if !entry.blocking_turn_cleared
                    && entry.blocking_turn_id.is_none()
                    && blocking_turn_id.is_some()
                {
                    entry.blocking_turn_id = blocking_turn_id.clone();
                }
                if entry.queued_at_ms.is_none() {
                    entry.queued_at_ms = *queued_at_ms;
                }
                if entry.dispatched_at_ms.is_none() {
                    entry.dispatched_at_ms = *dispatched_at_ms;
                }
                if entry.settled_at_ms.is_none() {
                    entry.settled_at_ms = *settled_at_ms;
                }
            }
            TimelinePayload::AgentMessageDeliveryUpdated {
                message_id,
                status,
                delivery_turn_id,
                blocking_turn_id,
                timestamp_ms,
            } => {
                let entry = map.entry(message_id.clone()).or_default();
                if entry
                    .delivery_status
                    .is_none_or(|prev| delivery_status_rank(*status) > delivery_status_rank(prev))
                {
                    entry.delivery_status = Some(*status);
                }
                if delivery_turn_id.is_some() {
                    entry.delivery_turn_id = delivery_turn_id.clone();
                }
                if matches!(
                    status,
                    AgentMessageDeliveryStatus::Dispatched
                        | AgentMessageDeliveryStatus::Settled
                        | AgentMessageDeliveryStatus::Dropped
                ) {
                    entry.blocking_turn_id = None;
                    entry.blocking_turn_cleared = true;
                } else if !entry.blocking_turn_cleared
                    && entry.blocking_turn_id.is_none()
                    && blocking_turn_id.is_some()
                {
                    entry.blocking_turn_id = blocking_turn_id.clone();
                }
                match status {
                    AgentMessageDeliveryStatus::Queued => {
                        entry.queued_at_ms.get_or_insert(*timestamp_ms);
                    }
                    AgentMessageDeliveryStatus::Dispatched => {
                        entry.dispatched_at_ms.get_or_insert(*timestamp_ms);
                    }
                    AgentMessageDeliveryStatus::Settled | AgentMessageDeliveryStatus::Dropped => {
                        entry.settled_at_ms.get_or_insert(*timestamp_ms);
                    }
                }
            }
            _ => {}
        }
    }
    map
}

pub(crate) type ResolvedGatesMap = (HashMap<String, String>, HashMap<String, Vec<Vec<String>>>);

pub(crate) fn collect_resolved_gates<E: std::borrow::Borrow<TimelineEvent>>(
    events: &[E],
) -> ResolvedGatesMap {
    let mut all_resolved_perms: HashMap<String, String> = HashMap::new();
    let mut all_resolved_questions: HashMap<String, Vec<Vec<String>>> = HashMap::new();
    for ev in events {
        let ev = ev.borrow();
        match &ev.payload {
            TimelinePayload::PermissionResolved {
                request_id,
                decision,
            } => {
                all_resolved_perms.insert(request_id.clone(), decision.clone());
            }
            TimelinePayload::QuestionResolved {
                request_id,
                answers,
            } => {
                all_resolved_questions.insert(request_id.clone(), answers.clone());
            }
            _ => {}
        }
    }
    (all_resolved_perms, all_resolved_questions)
}

pub(crate) type SettledMarkdownKey = (String, u64, usize, u64);

const SETTLED_MARKDOWN_CACHE_CAP: usize = 512;
const STREAMING_MARKDOWN_CACHE_CAP: usize = 32;

/// Bounded LRU-evicting cache for settled (non-streaming) Markdown blocks.
/// Keys include `(agent_id, seq, byte_len, fnv1a_64_content_hash)` so same-length in-place
/// edits never collide with stale cached AST blocks, and overflow evicts the oldest half
/// instead of suffering a full `.clear()` cache-cliff.
#[derive(Default)]
pub(crate) struct SettledMarkdownCache {
    entries: HashMap<SettledMarkdownKey, (u64, Vec<RichBlockView>)>,
    tick: u64,
}

impl SettledMarkdownCache {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    pub(crate) fn clear(&mut self) {
        self.entries.clear();
    }

    #[cfg(test)]
    pub(crate) fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.entries.len()
    }

    pub(crate) fn make_key(agent_id: &str, seq: u64, text: &str) -> SettledMarkdownKey {
        (
            agent_id.to_string(),
            seq,
            text.len(),
            crate::render::fnv1a_64(text.as_bytes()),
        )
    }

    pub(crate) fn get_by_key(&mut self, key: &SettledMarkdownKey) -> Option<Vec<RichBlockView>> {
        self.tick = self.tick.wrapping_add(1);
        let now_tick = self.tick;
        if let Some((last_used, blocks)) = self.entries.get_mut(key) {
            *last_used = now_tick;
            return Some(blocks.clone());
        }
        None
    }

    pub(crate) fn insert_by_key(&mut self, key: SettledMarkdownKey, blocks: Vec<RichBlockView>) {
        self.tick = self.tick.wrapping_add(1);
        let now_tick = self.tick;
        if self.entries.len() >= SETTLED_MARKDOWN_CACHE_CAP {
            self.evict_oldest_half();
        }
        self.entries.insert(key, (now_tick, blocks));
    }

    pub(crate) fn get_or_insert_with(
        &mut self,
        agent_id: &str,
        seq: u64,
        text: &str,
        build: impl FnOnce() -> Vec<RichBlockView>,
    ) -> Vec<RichBlockView> {
        let key = Self::make_key(agent_id, seq, text);
        if let Some(blocks) = self.get_by_key(&key) {
            return blocks;
        }
        let blocks = build();
        self.insert_by_key(key, blocks.clone());
        blocks
    }

    fn evict_oldest_half(&mut self) {
        let target_drop = self.entries.len() / 2;
        if target_drop == 0 {
            return;
        }
        let mut ticks: Vec<u64> = self.entries.values().map(|(t, _)| *t).collect();
        ticks.sort_unstable();
        if let Some(&cutoff) = ticks.get(target_drop) {
            self.entries.retain(|_, (t, _)| *t >= cutoff);
            // If duplicate ticks caused fewer evictions, drop arbitrarily down to cap / 2.
            let target_keep = SETTLED_MARKDOWN_CACHE_CAP / 2;
            while self.entries.len() > target_keep {
                let Some(k) = self.entries.keys().next().cloned() else {
                    break;
                };
                self.entries.remove(&k);
            }
        }
    }
}

struct StreamingMarkdownCacheEntry {
    version: (u32, u64),
    full_len: usize,
    full_hash: u64,
    settled_len: usize,
    settled_hash: u64,
    settled_blocks: Vec<RichBlockView>,
    tail_blocks: Vec<RichBlockView>,
    last_used: u64,
}

/// Incremental streaming Markdown cache that freezes settled leading blocks (split on blank-line
/// boundaries outside fenced code blocks, display math blocks, and multi-line HTML blocks) so
/// each token delta only re-parses and re-highlights the active tail block in O(tail) instead of
/// O(K²) over the full accumulated assistant reply.
#[derive(Default)]
pub(crate) struct StreamingMarkdownCache {
    entries: HashMap<(String, String), StreamingMarkdownCacheEntry>,
    tick: u64,
    #[cfg(test)]
    pub(crate) full_parses: usize,
    #[cfg(test)]
    pub(crate) incremental_tail_parses: usize,
}

impl StreamingMarkdownCache {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.entries.len()
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub(crate) fn remove(&mut self, key: &(String, String)) {
        self.entries.remove(key);
    }

    pub(crate) fn clear(&mut self) {
        self.entries.clear();
    }

    pub(crate) fn parse_or_update(
        &mut self,
        key: (String, String),
        text: &str,
    ) -> Vec<RichBlockView> {
        self.tick = self.tick.wrapping_add(1);
        let now_tick = self.tick;

        if let Some(existing) = self.entries.get_mut(&key) {
            existing.last_used = now_tick;
            if existing.full_len == text.len()
                && crate::render::fnv1a_64(text.as_bytes()) == existing.full_hash
            {
                let mut out =
                    Vec::with_capacity(existing.settled_blocks.len() + existing.tail_blocks.len());
                out.extend(existing.settled_blocks.iter().cloned());
                out.extend(existing.tail_blocks.iter().cloned());
                return out;
            }

            // O(tail) incremental fast path: `existing.settled_len` always ends on a blank-line
            // boundary outside open fences/math/HTML blocks, so scanning only `&text[settled_len..]`
            // yields the exact same split point without re-scanning or re-hashing the settled prefix.
            if existing.settled_len > 0
                && text.len() >= existing.settled_len
                && text.is_char_boundary(existing.settled_len)
                && crate::render::fnv1a_64(&text.as_bytes()[..existing.settled_len])
                    == existing.settled_hash
            {
                let remaining = &text[existing.settled_len..];
                let rel_split = find_settled_streaming_split(remaining);
                let split = existing.settled_len + rel_split;
                if rel_split > 0 {
                    let newly_settled = &remaining[..rel_split];
                    existing
                        .settled_blocks
                        .extend(parse_markdown_blocks(newly_settled, false));
                    existing.settled_len = split;
                    existing.settled_hash = crate::render::fnv1a_64_continue(
                        existing.settled_hash,
                        newly_settled.as_bytes(),
                    );
                }
                let tail = &text[split..];
                existing.tail_blocks = parse_markdown_blocks(tail, true);
                existing.full_len = text.len();
                existing.full_hash =
                    crate::render::fnv1a_64_continue(existing.settled_hash, tail.as_bytes());
                existing.last_used = now_tick;
                #[cfg(test)]
                {
                    self.incremental_tail_parses += 1;
                }
                let mut out =
                    Vec::with_capacity(existing.settled_blocks.len() + existing.tail_blocks.len());
                out.extend(existing.settled_blocks.iter().cloned());
                out.extend(existing.tail_blocks.iter().cloned());
                return out;
            }
        }

        let split = find_settled_streaming_split(text);
        let (settled_len, settled_hash, settled_blocks, tail_blocks, full_hash) = if split > 0 {
            let prefix = &text[..split];
            let tail = &text[split..];
            let s_hash = crate::render::fnv1a_64(prefix.as_bytes());
            let f_hash = crate::render::fnv1a_64_continue(s_hash, tail.as_bytes());
            (
                split,
                s_hash,
                parse_markdown_blocks(prefix, false),
                parse_markdown_blocks(tail, true),
                f_hash,
            )
        } else {
            (
                0,
                0,
                Vec::new(),
                parse_markdown_blocks(text, true),
                crate::render::fnv1a_64(text.as_bytes()),
            )
        };

        #[cfg(test)]
        {
            self.full_parses += 1;
        }

        let mut out = Vec::with_capacity(settled_blocks.len() + tail_blocks.len());
        out.extend(settled_blocks.iter().cloned());
        out.extend(tail_blocks.iter().cloned());

        if !self.entries.contains_key(&key) && self.entries.len() >= STREAMING_MARKDOWN_CACHE_CAP {
            self.evict_oldest_half();
        }
        self.entries.insert(
            key,
            StreamingMarkdownCacheEntry {
                version: (0, 0),
                full_len: text.len(),
                full_hash,
                settled_len,
                settled_hash,
                settled_blocks,
                tail_blocks,
                last_used: now_tick,
            },
        );
        out
    }

    fn evict_oldest_half(&mut self) {
        let target_drop = self.entries.len() / 2;
        if target_drop == 0 {
            return;
        }
        let mut ticks: Vec<u64> = self.entries.values().map(|e| e.last_used).collect();
        ticks.sort_unstable();
        if let Some(&cutoff) = ticks.get(target_drop) {
            self.entries.retain(|_, e| e.last_used >= cutoff);
            let target_keep = STREAMING_MARKDOWN_CACHE_CAP / 2;
            while self.entries.len() > target_keep {
                let Some(k) = self.entries.keys().next().cloned() else {
                    break;
                };
                self.entries.remove(&k);
            }
        }
    }

    #[inline]
    fn is_stale_streaming_version(
        incoming_version: (u32, u64),
        incoming_len: usize,
        existing: &StreamingMarkdownCacheEntry,
    ) -> bool {
        incoming_version < existing.version
            || (incoming_version == existing.version && incoming_len < existing.full_len)
    }

    fn probe_shared(
        &mut self,
        key: &(String, String),
        version: (u32, u64),
        text: &str,
    ) -> StreamingCacheProbe {
        self.tick = self.tick.wrapping_add(1);
        let now_tick = self.tick;
        let Some(existing) = self.entries.get_mut(key) else {
            return StreamingCacheProbe::Miss;
        };
        existing.last_used = now_tick;
        if existing.full_len == text.len()
            && crate::render::fnv1a_64(text.as_bytes()) == existing.full_hash
        {
            if version > existing.version {
                existing.version = version;
            }
            let mut out =
                Vec::with_capacity(existing.settled_blocks.len() + existing.tail_blocks.len());
            out.extend(existing.settled_blocks.iter().cloned());
            out.extend(existing.tail_blocks.iter().cloned());
            return StreamingCacheProbe::Hit(out);
        }
        if existing.version.0 == version.0
            && existing.settled_len > 0
            && text.len() >= existing.settled_len
            && text.is_char_boundary(existing.settled_len)
        {
            return StreamingCacheProbe::IncrementalBase {
                settled_len: existing.settled_len,
                settled_hash: existing.settled_hash,
            };
        }
        StreamingCacheProbe::Miss
    }

    #[allow(clippy::too_many_arguments)]
    fn commit_incremental_if_matching(
        &mut self,
        key: &(String, String),
        version: (u32, u64),
        full_len: usize,
        base_settled_len: usize,
        base_settled_hash: u64,
        new_settled_len: usize,
        new_settled_hash: u64,
        new_full_hash: u64,
        newly_settled_blocks: Vec<RichBlockView>,
        tail_blocks: Vec<RichBlockView>,
    ) -> Option<Vec<RichBlockView>> {
        self.tick = self.tick.wrapping_add(1);
        let now_tick = self.tick;
        let existing = self.entries.get_mut(key)?;
        if existing.settled_len != base_settled_len || existing.settled_hash != base_settled_hash {
            return None;
        }
        #[cfg(test)]
        {
            self.incremental_tail_parses += 1;
        }
        if Self::is_stale_streaming_version(version, full_len, existing) {
            // A fresher streaming frame (higher `(epoch, seq)`, or longer text at equal version)
            // already committed with the same settled prefix; return exact blocks without regressing.
            let mut out = Vec::with_capacity(
                existing.settled_blocks.len() + newly_settled_blocks.len() + tail_blocks.len(),
            );
            out.extend(existing.settled_blocks.iter().cloned());
            out.extend(newly_settled_blocks);
            out.extend(tail_blocks);
            return Some(out);
        }
        if !newly_settled_blocks.is_empty() {
            existing.settled_blocks.extend(newly_settled_blocks);
            existing.settled_len = new_settled_len;
            existing.settled_hash = new_settled_hash;
        }
        existing.version = version;
        existing.tail_blocks = tail_blocks;
        existing.full_len = full_len;
        existing.full_hash = new_full_hash;
        existing.last_used = now_tick;
        let mut out =
            Vec::with_capacity(existing.settled_blocks.len() + existing.tail_blocks.len());
        out.extend(existing.settled_blocks.iter().cloned());
        out.extend(existing.tail_blocks.iter().cloned());
        Some(out)
    }

    #[allow(clippy::too_many_arguments)]
    fn insert_full_if_not_stale(
        &mut self,
        key: (String, String),
        version: (u32, u64),
        full_len: usize,
        full_hash: u64,
        settled_len: usize,
        settled_hash: u64,
        settled_blocks: Vec<RichBlockView>,
        tail_blocks: Vec<RichBlockView>,
    ) {
        self.tick = self.tick.wrapping_add(1);
        let now_tick = self.tick;
        #[cfg(test)]
        {
            self.full_parses += 1;
        }
        if self
            .entries
            .get(&key)
            .is_some_and(|existing| Self::is_stale_streaming_version(version, full_len, existing))
        {
            return;
        }
        if !self.entries.contains_key(&key) && self.entries.len() >= STREAMING_MARKDOWN_CACHE_CAP {
            self.evict_oldest_half();
        }
        self.entries.insert(
            key,
            StreamingMarkdownCacheEntry {
                version,
                full_len,
                full_hash,
                settled_len,
                settled_hash,
                settled_blocks,
                tail_blocks,
                last_used: now_tick,
            },
        );
    }
}

enum StreamingCacheProbe {
    Hit(Vec<RichBlockView>),
    IncrementalBase {
        settled_len: usize,
        settled_hash: u64,
    },
    Miss,
}

fn starts_with_unordered_markdown_list_marker(line: &str) -> bool {
    let bytes = line.as_bytes();
    bytes.len() >= 2 && matches!(bytes[0], b'-' | b'*' | b'+') && matches!(bytes[1], b' ' | b'\t')
}

fn starts_with_markdown_list_marker(line: &str) -> bool {
    if starts_with_unordered_markdown_list_marker(line) {
        return true;
    }
    let bytes = line.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() && i < 9 && bytes[i].is_ascii_digit() {
        i += 1;
    }
    i > 0
        && i + 1 < bytes.len()
        && matches!(bytes[i], b'.' | b')')
        && matches!(bytes[i + 1], b' ' | b'\t')
}

fn line_has_link_ref_definition(line: &str) -> bool {
    let trimmed = line.trim_start();
    if !trimmed.starts_with('[') {
        return false;
    }
    if let Some(close) = trimmed.find("]:") {
        close > 1
    } else {
        false
    }
}

/// Find the furthest byte offset in `markdown` where all preceding Markdown blocks are strictly
/// settled:
/// 1. Blank-line boundaries outside open code fences, display math, and multi-line HTML blocks.
/// 2. Immediately after a closed top-level (col-0) code fence or display math block once a new
///    non-indented block begins.
/// 3. Between adjacent top-level (col-0) unordered bullet list items (`- ` / `* ` / `+ `), keeping
///    long bulleted lists O(tail) instead of re-parsing 30+ items per 32ms delta.
///
/// Returns `0` when no safe settled prefix exists.
pub(crate) fn find_settled_streaming_split(markdown: &str) -> usize {
    let mut open_fence: Option<(u8, usize, bool)> = None;
    let mut open_dollar_block: Option<bool> = None;
    let mut open_bracket_block: Option<bool> = None;
    let mut open_html_end: Option<&'static str> = None;

    let mut prev_blank = false;
    let mut just_closed_top_level_block_at: Option<usize> = None;
    let mut in_col0_unordered_list = false;
    let mut in_ordered_list = false;
    let mut candidate_split: usize = 0;
    let mut last_safe_split: usize = 0;

    let bytes = markdown.as_bytes();
    let mut pos = 0usize;
    while pos < bytes.len() {
        let line_start = pos;
        let line_end = match bytes[pos..].iter().position(|&b| b == b'\n') {
            Some(rel) => pos + rel + 1,
            None => bytes.len(),
        };
        let raw_line = &markdown[line_start..line_end];
        let line = raw_line.trim_end_matches(&['\r', '\n'][..]);
        let trimmed = line.trim();

        // If any link reference definition appears anywhere in the document, fall back to full
        // parse so earlier reference links `[foo]` resolve against trailing `[foo]: url`.
        if open_fence.is_none() && line_has_link_ref_definition(line) {
            return 0;
        }

        if open_fence.is_none()
            && open_dollar_block.is_none()
            && open_bracket_block.is_none()
            && open_html_end.is_none()
            && !trimmed.is_empty()
        {
            let starts_indented = line.starts_with(' ') || line.starts_with('\t');
            let starts_col0_unordered =
                !starts_indented && starts_with_unordered_markdown_list_marker(line);
            let starts_col0_ordered = !starts_indented
                && !starts_col0_unordered
                && starts_with_markdown_list_marker(line);

            if prev_blank {
                let starts_continuation = starts_indented
                    || line.starts_with('>')
                    || line.starts_with('|')
                    || line.starts_with('[')
                    || starts_with_markdown_list_marker(line);
                if !starts_continuation && candidate_split > 0 {
                    last_safe_split = candidate_split;
                }
                in_col0_unordered_list = starts_col0_unordered;
                in_ordered_list = starts_col0_ordered;
            } else {
                if let Some(closed_at) = just_closed_top_level_block_at
                    && !starts_indented
                    && !starts_with_markdown_list_marker(line)
                    && !line.starts_with('>')
                {
                    last_safe_split = closed_at;
                }
                if starts_col0_unordered {
                    if in_col0_unordered_list && line_start > 0 {
                        last_safe_split = line_start;
                    }
                    in_col0_unordered_list = true;
                    in_ordered_list = false;
                } else if starts_col0_ordered {
                    in_col0_unordered_list = false;
                    in_ordered_list = true;
                } else if !starts_indented {
                    in_col0_unordered_list = false;
                    in_ordered_list = false;
                }
            }
            just_closed_top_level_block_at = None;
        }

        if let Some(end_tag) = open_html_end {
            if line.to_ascii_lowercase().contains(end_tag) {
                open_html_end = None;
            }
            prev_blank = false;
            pos = line_end;
            continue;
        }

        // Fence open / close tracking (supports ``` / ```` / ~~~ with up to 3 leading spaces)
        let indent = line.bytes().take_while(|&b| b == b' ').count();
        let after_indent = if indent <= 3 { &line[indent..] } else { "" };
        if let Some(first_b) = after_indent.as_bytes().first().copied()
            && (first_b == b'`' || first_b == b'~')
        {
            let run_len = after_indent.bytes().take_while(|&b| b == first_b).count();
            if run_len >= 3 {
                let rest = &after_indent[run_len..];
                match open_fence {
                    None => {
                        // CommonMark: backtick fence info string cannot contain backticks
                        if first_b == b'~' || !rest.contains('`') {
                            let is_top_level =
                                indent == 0 && !in_col0_unordered_list && !in_ordered_list;
                            open_fence = Some((first_b, run_len, is_top_level));
                            prev_blank = false;
                            pos = line_end;
                            continue;
                        }
                    }
                    Some((ch, open_len, is_top_level))
                        if ch == first_b && run_len >= open_len && rest.trim().is_empty() =>
                    {
                        open_fence = None;
                        if is_top_level {
                            just_closed_top_level_block_at = Some(line_end);
                        }
                        prev_blank = false;
                        pos = line_end;
                        continue;
                    }
                    _ => {}
                }
            }
        }

        if open_fence.is_some() {
            prev_blank = false;
            pos = line_end;
            continue;
        }

        // Display math tracking (`$$` / `\[...\]`) matching `render::streaming`
        if let Some(is_top_level) = open_dollar_block {
            if trimmed == "$$" || trimmed.ends_with("$$") {
                open_dollar_block = None;
                if is_top_level {
                    just_closed_top_level_block_at = Some(line_end);
                }
            }
            prev_blank = false;
            pos = line_end;
            continue;
        }
        if let Some(is_top_level) = open_bracket_block {
            if trimmed.contains("\\]") {
                open_bracket_block = None;
                if is_top_level {
                    just_closed_top_level_block_at = Some(line_end);
                }
            }
            prev_blank = false;
            pos = line_end;
            continue;
        }

        let math_top_level = indent == 0 && !in_col0_unordered_list && !in_ordered_list;
        if trimmed == "$$" {
            open_dollar_block = Some(math_top_level);
            prev_blank = false;
            pos = line_end;
            continue;
        } else if let Some(rest) = trimmed.strip_prefix("$$")
            && !rest.contains("$$")
        {
            open_dollar_block = Some(math_top_level);
            prev_blank = false;
            pos = line_end;
            continue;
        } else if let Some(rest) = trimmed.strip_prefix("\\[")
            && !rest.contains("\\]")
        {
            open_bracket_block = Some(math_top_level);
            prev_blank = false;
            pos = line_end;
            continue;
        }

        // Multi-line HTML block types 1 & 2 and Orbit inline directives that can span blank lines
        if trimmed.starts_with('<') {
            let lower = trimmed.to_ascii_lowercase();
            let is_self_closing_directive = (lower.starts_with("<orbit-artifact")
                || lower.starts_with("<agent-embed"))
                && trimmed.ends_with("/>");
            let end_marker = if is_self_closing_directive {
                None
            } else if lower.starts_with("<!--") {
                Some("-->")
            } else if lower.starts_with("<pre") {
                Some("</pre>")
            } else if lower.starts_with("<script") {
                Some("</script>")
            } else if lower.starts_with("<style") {
                Some("</style>")
            } else if lower.starts_with("<textarea") {
                Some("</textarea>")
            } else if lower.starts_with("<orbit-artifact") {
                Some("</orbit-artifact>")
            } else if lower.starts_with("<agent-embed") {
                Some("</agent-embed>")
            } else {
                None
            };
            if let Some(end_tag) = end_marker
                && !lower.contains(end_tag)
            {
                open_html_end = Some(end_tag);
                prev_blank = false;
                pos = line_end;
                continue;
            }
        }

        if trimmed.is_empty() {
            prev_blank = true;
            candidate_split = line_end;
            just_closed_top_level_block_at = None;
            in_col0_unordered_list = false;
            in_ordered_list = false;
        } else {
            prev_blank = false;
        }

        pos = line_end;
    }

    last_safe_split
}

#[derive(Default)]
pub(crate) struct StageMarkdownCaches {
    pub(crate) settled: SettledMarkdownCache,
    pub(crate) streaming: StreamingMarkdownCache,
}

impl StageMarkdownCaches {
    #[cfg_attr(not(feature = "app-core"), allow(dead_code))]
    pub(crate) fn clear(&mut self) {
        self.settled.clear();
        self.streaming.clear();
    }

    #[cfg(test)]
    pub(crate) fn is_empty(&self) -> bool {
        self.settled.is_empty() && self.streaming.is_empty()
    }
}

enum MarkdownCacheAccess<'a> {
    Exclusive {
        settled: &'a mut SettledMarkdownCache,
        streaming: &'a mut StreamingMarkdownCache,
    },
    Shared(&'a std::sync::Mutex<StageMarkdownCaches>),
}

impl MarkdownCacheAccess<'_> {
    fn get_or_insert_settled(
        &mut self,
        agent_id: &str,
        seq: u64,
        text: &str,
        clear_streaming_item_id: Option<&str>,
        build: impl FnOnce() -> Vec<RichBlockView>,
    ) -> Vec<RichBlockView> {
        match self {
            Self::Exclusive { settled, streaming } => {
                if let Some(item_id) = clear_streaming_item_id
                    && !item_id.is_empty()
                    && !streaming.is_empty()
                {
                    streaming.remove(&(agent_id.to_string(), item_id.to_string()));
                }
                settled.get_or_insert_with(agent_id, seq, text, build)
            }
            Self::Shared(mutex) => {
                // Compute content hash completely outside the mutex.
                let key = SettledMarkdownCache::make_key(agent_id, seq, text);
                {
                    let mut caches = mutex.lock().unwrap_or_else(|p| p.into_inner());
                    if let Some(item_id) = clear_streaming_item_id
                        && !item_id.is_empty()
                        && !caches.streaming.is_empty()
                    {
                        caches
                            .streaming
                            .remove(&(agent_id.to_string(), item_id.to_string()));
                    }
                    if let Some(blocks) = caches.settled.get_by_key(&key) {
                        return blocks;
                    }
                }
                // Parse Markdown and run syntect highlighting completely unlocked so concurrent
                // conversations on the same host never serialize behind one another.
                let blocks = build();
                {
                    let mut caches = mutex.lock().unwrap_or_else(|p| p.into_inner());
                    caches.settled.insert_by_key(key, blocks.clone());
                }
                blocks
            }
        }
    }

    fn parse_or_update_streaming(
        &mut self,
        slot_key: (String, String),
        version: (u32, u64),
        text: &str,
    ) -> Vec<RichBlockView> {
        match self {
            Self::Exclusive { streaming, .. } => streaming.parse_or_update(slot_key, text),
            Self::Shared(mutex) => {
                let probe = {
                    let mut caches = mutex.lock().unwrap_or_else(|p| p.into_inner());
                    caches.streaming.probe_shared(&slot_key, version, text)
                };
                match probe {
                    StreamingCacheProbe::Hit(blocks) => return blocks,
                    StreamingCacheProbe::IncrementalBase {
                        settled_len,
                        settled_hash,
                    } if crate::render::fnv1a_64(&text.as_bytes()[..settled_len])
                        == settled_hash =>
                    {
                        // Parse newly settled paragraphs + active tail completely unlocked so
                        // concurrent streaming sessions on the same host never serialize.
                        let remaining = &text[settled_len..];
                        let rel_split = find_settled_streaming_split(remaining);
                        let new_settled_len = settled_len + rel_split;
                        let (newly_settled_blocks, new_settled_hash) = if rel_split > 0 {
                            let newly_settled = &remaining[..rel_split];
                            (
                                parse_markdown_blocks(newly_settled, false),
                                crate::render::fnv1a_64_continue(
                                    settled_hash,
                                    newly_settled.as_bytes(),
                                ),
                            )
                        } else {
                            (Vec::new(), settled_hash)
                        };
                        let tail = &text[new_settled_len..];
                        let tail_blocks = parse_markdown_blocks(tail, true);
                        let new_full_hash =
                            crate::render::fnv1a_64_continue(new_settled_hash, tail.as_bytes());
                        let committed = {
                            let mut caches = mutex.lock().unwrap_or_else(|p| p.into_inner());
                            caches.streaming.commit_incremental_if_matching(
                                &slot_key,
                                version,
                                text.len(),
                                settled_len,
                                settled_hash,
                                new_settled_len,
                                new_settled_hash,
                                new_full_hash,
                                newly_settled_blocks,
                                tail_blocks,
                            )
                        };
                        if let Some(blocks) = committed {
                            return blocks;
                        }
                    }
                    StreamingCacheProbe::IncrementalBase { .. } | StreamingCacheProbe::Miss => {}
                }

                // Full parse completely unlocked, then commit briefly under the mutex.
                let split = find_settled_streaming_split(text);
                let (settled_len, settled_hash, settled_blocks, tail_blocks, full_hash) =
                    if split > 0 {
                        let prefix = &text[..split];
                        let tail = &text[split..];
                        let s_hash = crate::render::fnv1a_64(prefix.as_bytes());
                        let f_hash = crate::render::fnv1a_64_continue(s_hash, tail.as_bytes());
                        (
                            split,
                            s_hash,
                            parse_markdown_blocks(prefix, false),
                            parse_markdown_blocks(tail, true),
                            f_hash,
                        )
                    } else {
                        (
                            0,
                            0,
                            Vec::new(),
                            parse_markdown_blocks(text, true),
                            crate::render::fnv1a_64(text.as_bytes()),
                        )
                    };
                let mut out = Vec::with_capacity(settled_blocks.len() + tail_blocks.len());
                out.extend(settled_blocks.iter().cloned());
                out.extend(tail_blocks.iter().cloned());
                {
                    let mut caches = mutex.lock().unwrap_or_else(|p| p.into_inner());
                    caches.streaming.insert_full_if_not_stale(
                        slot_key,
                        version,
                        text.len(),
                        full_hash,
                        settled_len,
                        settled_hash,
                        settled_blocks,
                        tail_blocks,
                    );
                }
                out
            }
        }
    }
}

#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub(crate) fn render_timeline_event_view(
    agent_id: &str,
    agent_cwd: Option<&str>,
    ev: &TimelineEvent,
    all_resolved_perms: &HashMap<String, String>,
    all_resolved_questions: &HashMap<String, Vec<Vec<String>>>,
    delivery_updates: &HashMap<String, AgentMessageDeliveryFold>,
    highlight_diff: bool,
    markdown_cache: &mut SettledMarkdownCache,
    streaming_markdown_cache: &mut StreamingMarkdownCache,
) -> Option<TimelineItemView> {
    render_timeline_event_view_in_session(
        agent_id,
        agent_cwd,
        ev,
        all_resolved_perms,
        all_resolved_questions,
        delivery_updates,
        highlight_diff,
        markdown_cache,
        streaming_markdown_cache,
        &crate::stage::AgentMessageRenderContext::delegated(),
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn render_timeline_event_view_with_shared_caches(
    agent_id: &str,
    agent_cwd: Option<&str>,
    ev: &TimelineEvent,
    all_resolved_perms: &HashMap<String, String>,
    all_resolved_questions: &HashMap<String, Vec<Vec<String>>>,
    delivery_updates: &HashMap<String, AgentMessageDeliveryFold>,
    highlight_diff: bool,
    markdown_caches: &std::sync::Mutex<StageMarkdownCaches>,
) -> Option<TimelineItemView> {
    render_timeline_event_view_in_session_core(
        agent_id,
        agent_cwd,
        ev,
        all_resolved_perms,
        all_resolved_questions,
        delivery_updates,
        highlight_diff,
        MarkdownCacheAccess::Shared(markdown_caches),
        &crate::stage::AgentMessageRenderContext::delegated(),
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn render_timeline_event_view_in_session(
    agent_id: &str,
    agent_cwd: Option<&str>,
    ev: &TimelineEvent,
    all_resolved_perms: &HashMap<String, String>,
    all_resolved_questions: &HashMap<String, Vec<Vec<String>>>,
    delivery_updates: &HashMap<String, AgentMessageDeliveryFold>,
    highlight_diff: bool,
    markdown_cache: &mut SettledMarkdownCache,
    streaming_markdown_cache: &mut StreamingMarkdownCache,
    agent_message_ctx: &crate::stage::AgentMessageRenderContext,
) -> Option<TimelineItemView> {
    render_timeline_event_view_in_session_core(
        agent_id,
        agent_cwd,
        ev,
        all_resolved_perms,
        all_resolved_questions,
        delivery_updates,
        highlight_diff,
        MarkdownCacheAccess::Exclusive {
            settled: markdown_cache,
            streaming: streaming_markdown_cache,
        },
        agent_message_ctx,
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn render_timeline_event_view_in_session_with_shared_caches(
    agent_id: &str,
    agent_cwd: Option<&str>,
    ev: &TimelineEvent,
    all_resolved_perms: &HashMap<String, String>,
    all_resolved_questions: &HashMap<String, Vec<Vec<String>>>,
    delivery_updates: &HashMap<String, AgentMessageDeliveryFold>,
    highlight_diff: bool,
    markdown_caches: &std::sync::Mutex<StageMarkdownCaches>,
    agent_message_ctx: &crate::stage::AgentMessageRenderContext,
) -> Option<TimelineItemView> {
    render_timeline_event_view_in_session_core(
        agent_id,
        agent_cwd,
        ev,
        all_resolved_perms,
        all_resolved_questions,
        delivery_updates,
        highlight_diff,
        MarkdownCacheAccess::Shared(markdown_caches),
        agent_message_ctx,
    )
}

#[allow(clippy::too_many_arguments)]
fn render_timeline_event_view_in_session_core(
    agent_id: &str,
    agent_cwd: Option<&str>,
    ev: &TimelineEvent,
    all_resolved_perms: &HashMap<String, String>,
    all_resolved_questions: &HashMap<String, Vec<Vec<String>>>,
    delivery_updates: &HashMap<String, AgentMessageDeliveryFold>,
    highlight_diff: bool,
    mut markdown_caches: MarkdownCacheAccess<'_>,
    agent_message_ctx: &crate::stage::AgentMessageRenderContext,
) -> Option<TimelineItemView> {
    let ts_ms = Some(ev.timestamp.timestamp_millis());
    let turn_id = ev
        .turn_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    match &ev.payload {
        TimelinePayload::UserPrompt {
            message_id,
            text,
            badges,
        } => {
            let trimmed = text.trim_start();
            let cleaned_for_blocks = if trimmed.starts_with("<orbit-")
                || trimmed.starts_with("<WORKSPACE_RULES")
                || trimmed.starts_with("<ATTACHED_CONTEXT")
            {
                orbit_protocol::clean_agent_message_display_body(text)
            } else {
                None
            };
            let (display_text, slash_directive, inferred_badges) =
                crate::stage::clean_user_prompt_presentation_with_badges(text, badges);
            let parse_src = cleaned_for_blocks.as_deref().unwrap_or(text.as_str());
            let code_highlight_cap = if highlight_diff {
                crate::render::DEFAULT_MARKDOWN_CODE_HIGHLIGHT_LINES
            } else {
                crate::render::HISTORICAL_MARKDOWN_CODE_HIGHLIGHT_LINES
            };
            let blocks =
                markdown_caches.get_or_insert_settled(agent_id, ev.seq, parse_src, None, || {
                    crate::render::parse_markdown_blocks_with_options(
                        parse_src,
                        false,
                        false,
                        code_highlight_cap,
                    )
                });
            // A native steer opens a new visible segment, but subsequent items still
            // carry the running turn's ID. Only redirect on confirmed delivery, never
            // just because the user submitted a prompt while the agent was busy.
            let turn_id = delivery_updates
                .get(message_id)
                .filter(|delivery| {
                    matches!(
                        delivery.delivery_status,
                        Some(
                            AgentMessageDeliveryStatus::Dispatched
                                | AgentMessageDeliveryStatus::Settled
                        )
                    )
                })
                .and_then(|delivery| delivery.delivery_turn_id.as_deref())
                .map(str::trim)
                .filter(|tid| !tid.is_empty())
                .map(ToOwned::to_owned)
                .or(turn_id);
            Some(TimelineItemView::UserPrompt {
                seq: ev.seq,
                turn_id,
                message_id: message_id.clone(),
                text: text.clone(),
                display_text,
                slash_directive,
                badges: badges.clone(),
                inferred_badges,
                blocks,
                timestamp_ms: ts_ms,
            })
        }
        TimelinePayload::AssistantThinking { item_id, text } => {
            Some(TimelineItemView::AssistantThinking {
                seq: ev.seq,
                turn_id,
                item_id: item_id.clone(),
                text: text.trim().to_string(),
                timestamp_ms: ts_ms,
            })
        }
        TimelinePayload::AssistantMessage {
            item_id,
            text,
            streaming,
        } => {
            if let Some(warning_msg) = extract_legacy_provider_warning_text(text) {
                Some(build_projected_notice_item(
                    ev.seq,
                    turn_id,
                    "warning".into(),
                    warning_msg,
                    ts_ms,
                ))
            } else if *streaming {
                let slot_key = (
                    agent_id.to_string(),
                    if item_id.is_empty() {
                        format!("seq:{}", ev.seq)
                    } else {
                        item_id.clone()
                    },
                );
                let blocks =
                    markdown_caches.parse_or_update_streaming(slot_key, (ev.epoch, ev.seq), text);
                Some(TimelineItemView::AssistantMessage {
                    seq: ev.seq,
                    turn_id,
                    item_id: item_id.clone(),
                    text: text.clone(),
                    streaming: true,
                    blocks,
                    timestamp_ms: ts_ms,
                })
            } else {
                let code_highlight_cap = if highlight_diff {
                    crate::render::DEFAULT_MARKDOWN_CODE_HIGHLIGHT_LINES
                } else {
                    crate::render::HISTORICAL_MARKDOWN_CODE_HIGHLIGHT_LINES
                };
                let blocks = markdown_caches.get_or_insert_settled(
                    agent_id,
                    ev.seq,
                    text,
                    Some(item_id.as_str()),
                    || {
                        crate::render::parse_markdown_blocks_with_options(
                            text,
                            false,
                            true,
                            code_highlight_cap,
                        )
                    },
                );
                Some(TimelineItemView::AssistantMessage {
                    seq: ev.seq,
                    turn_id,
                    item_id: item_id.clone(),
                    text: text.clone(),
                    streaming: false,
                    blocks,
                    timestamp_ms: ts_ms,
                })
            }
        }
        TimelinePayload::ToolCall {
            call_id,
            status,
            detail,
            background_task,
        } => {
            let (summary_title, diff_files) = summarize_tool_detail(detail, highlight_diff);
            let step_descriptor = Some(crate::stage::describe_tool_detail(
                *status,
                &summary_title,
                detail,
                &diff_files,
                agent_cwd,
            ));
            Some(TimelineItemView::ToolCall {
                seq: ev.seq,
                turn_id,
                call_id: call_id.clone(),
                status: *status,
                summary_title,
                detail: slim_tool_detail_for_stage(detail),
                background_task: background_task.clone(),
                step_descriptor,
                diff_files,
                timestamp_ms: ts_ms,
            })
        }
        TimelinePayload::PermissionRequest {
            request_id,
            title,
            detail,
            allowed_decisions,
            guardian_assessment,
            plan_approval,
        } => {
            let (_, diff_files) = summarize_tool_detail(detail, highlight_diff);
            let safety = crate::safety::assess_permission_from_detail(
                request_id,
                title,
                detail,
                allowed_decisions,
                guardian_assessment.as_ref(),
                plan_approval.as_ref(),
                false,
            );
            Some(TimelineItemView::PermissionRequest {
                seq: ev.seq,
                turn_id,
                request_id: request_id.clone(),
                title: title.clone(),
                detail: detail.clone(),
                allowed_decisions: allowed_decisions.clone(),
                resolved_decision: all_resolved_perms.get(request_id).cloned(),
                guardian_assessment: guardian_assessment.clone(),
                plan_approval: plan_approval.clone(),
                human_only: safety.human_only,
                batch_eligible: safety.batch_eligible,
                safety_risk_level: Some(safety.risk_level),
                diff_files,
                timestamp_ms: ts_ms,
            })
        }
        TimelinePayload::QuestionRequest {
            request_id,
            questions,
        } => Some(TimelineItemView::QuestionRequest {
            seq: ev.seq,
            turn_id,
            request_id: request_id.clone(),
            questions: questions.clone(),
            resolved_answers: all_resolved_questions.get(request_id).cloned(),
            timestamp_ms: ts_ms,
        }),
        TimelinePayload::Notice { level, message } => Some(build_projected_notice_item(
            ev.seq,
            turn_id,
            level.clone(),
            message.clone(),
            ts_ms,
        )),
        TimelinePayload::AgentMessage {
            message_id,
            kind,
            source_agent_id,
            source_host_id,
            source_title,
            event,
            text,
            permission_context,
            delivery_status,
            delivery_turn_id,
            blocking_turn_id,
            queued_at_ms,
            dispatched_at_ms,
            settled_at_ms,
        } => {
            let cleaned_for_blocks = if *kind == orbit_protocol::AgentMessageKind::DirectMessage
                && permission_context.is_none()
            {
                orbit_protocol::clean_agent_message_display_body(text)
            } else {
                None
            };
            let parse_src = cleaned_for_blocks.as_deref().unwrap_or(text.as_str());
            let code_highlight_cap = if highlight_diff {
                crate::render::DEFAULT_MARKDOWN_CODE_HIGHLIGHT_LINES
            } else {
                crate::render::HISTORICAL_MARKDOWN_CODE_HIGHLIGHT_LINES
            };
            let blocks =
                markdown_caches.get_or_insert_settled(agent_id, ev.seq, parse_src, None, || {
                    crate::render::parse_markdown_blocks_with_options(
                        parse_src,
                        false,
                        false,
                        code_highlight_cap,
                    )
                });
            let folded = delivery_updates.get(message_id);
            let resolved_status = match (delivery_status, folded.and_then(|f| f.delivery_status)) {
                (Some(a), Some(b)) => {
                    if delivery_status_rank(b) >= delivery_status_rank(*a) {
                        Some(b)
                    } else {
                        Some(*a)
                    }
                }
                (Some(a), None) => Some(*a),
                (None, Some(b)) => Some(b),
                (None, None) => None,
            };
            let env_meta = crate::stage::parse_orbit_system_envelope_meta(text);
            let display_source_agent_id = source_agent_id
                .clone()
                .or_else(|| env_meta.as_ref().and_then(|m| m.source_agent_id.clone()));
            let display_source_host_id = source_host_id
                .clone()
                .or_else(|| env_meta.as_ref().and_then(|m| m.source_host_id.clone()));
            let display_source_title = source_title
                .clone()
                .or_else(|| env_meta.as_ref().and_then(|m| m.source_title.clone()));
            let display_event = event
                .clone()
                .or_else(|| env_meta.as_ref().and_then(|m| m.event.clone()));
            let (visibility, clean_text) = crate::stage::classify_agent_message_in_session(
                *kind,
                text,
                display_event.as_deref(),
                display_source_agent_id.as_deref(),
                display_source_title.as_deref(),
                permission_context.is_some(),
                agent_message_ctx,
            );
            Some(TimelineItemView::AgentMessage {
                seq: ev.seq,
                turn_id,
                message_id: message_id.clone(),
                kind: *kind,
                source_agent_id: source_agent_id.clone(),
                source_host_id: source_host_id.clone(),
                source_title: source_title.clone(),
                event: event.clone(),
                display_source_agent_id,
                display_source_host_id,
                display_source_title,
                display_event,
                text: text.clone(),
                permission_context: permission_context.clone(),
                delivery_status: resolved_status,
                delivery_turn_id: folded
                    .and_then(|f| f.delivery_turn_id.clone())
                    .or_else(|| delivery_turn_id.clone()),
                blocking_turn_id: if folded.is_some_and(|f| f.blocking_turn_cleared) {
                    None
                } else {
                    folded
                        .and_then(|f| f.blocking_turn_id.clone())
                        .or_else(|| blocking_turn_id.clone())
                },
                queued_at_ms: queued_at_ms.or_else(|| folded.and_then(|f| f.queued_at_ms)),
                dispatched_at_ms: folded
                    .and_then(|f| f.dispatched_at_ms)
                    .or(*dispatched_at_ms),
                settled_at_ms: folded.and_then(|f| f.settled_at_ms).or(*settled_at_ms),
                visibility,
                clean_text,
                blocks,
                timestamp_ms: ts_ms,
            })
        }
        TimelinePayload::StatusChanged {
            status: AgentStatus::Error { message, .. },
        } => (!message.trim().is_empty()).then(|| {
            build_projected_notice_item(ev.seq, turn_id, "error".into(), message.clone(), ts_ms)
        }),
        TimelinePayload::StatusChanged {
            status: AgentStatus::AutonomousWakeup { source, .. },
        } => Some(TimelineItemView::Notice {
            seq: ev.seq,
            turn_id,
            level: "wakeup".into(),
            message: format_autonomous_wakeup_notice(source),
            retry: None,
            timestamp_ms: ts_ms,
        }),
        TimelinePayload::PermissionResolved { .. }
        | TimelinePayload::QuestionResolved { .. }
        | TimelinePayload::AgentMessageDeliveryUpdated { .. }
        | TimelinePayload::StatusChanged { .. } => None,
    }
}

pub(crate) fn build_projected_notice_item(
    seq: u64,
    turn_id: Option<String>,
    level: String,
    message: String,
    timestamp_ms: Option<i64>,
) -> TimelineItemView {
    if level != "wakeup"
        && level != "compaction"
        && level != "compaction_live"
        && let Some((attempt, max_attempts, merged_count, already_recovered, detail)) =
            parse_projected_retry_notice(&message)
    {
        let normalized_msg = orbit_protocol::format_api_retry_notice_message(
            attempt,
            max_attempts,
            merged_count,
            already_recovered,
            &detail,
        );
        let effective_level = if already_recovered && level == "error" {
            "warning".to_string()
        } else {
            level
        };
        let retry = Some(orbit_protocol::build_retry_notice_view(
            attempt,
            max_attempts,
            merged_count,
            already_recovered,
            &detail,
        ));
        return TimelineItemView::Notice {
            seq,
            turn_id,
            level: effective_level,
            message: normalized_msg,
            retry,
            timestamp_ms,
        };
    }

    TimelineItemView::Notice {
        seq,
        turn_id,
        level,
        message,
        retry: None,
        timestamp_ms,
    }
}

fn parse_projected_retry_notice(message: &str) -> Option<(u32, Option<u32>, u32, bool, String)> {
    if !message.contains('\n') {
        let parsed = orbit_protocol::parse_api_retry_notice(message)?;
        return Some((
            parsed.attempt,
            parsed.max_attempts,
            1,
            parsed.already_recovered,
            parsed.detail,
        ));
    }

    let mut max_attempt = 0u32;
    let mut max_attempts: Option<u32> = None;
    let mut merged_count = 0u32;
    let mut any_recovered = false;
    let mut latest_detail = String::new();

    for line in message.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let parsed = orbit_protocol::parse_api_retry_notice(trimmed)?;
        merged_count = merged_count.saturating_add(1);
        if parsed.attempt >= max_attempt {
            max_attempt = parsed.attempt;
            if !parsed.detail.is_empty() {
                latest_detail = parsed.detail;
            }
        }
        if parsed.max_attempts.is_some() {
            max_attempts = parsed.max_attempts;
        }
        if parsed.already_recovered {
            any_recovered = true;
        }
    }

    if merged_count == 0 {
        return None;
    }

    Some((
        max_attempt,
        max_attempts,
        merged_count,
        any_recovered,
        latest_detail,
    ))
}

pub(crate) fn extract_legacy_provider_warning_text(text: &str) -> Option<String> {
    if !text.contains('⚠') {
        return None;
    }
    let mut warnings = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let rest = trimmed.strip_prefix('⚠')?.trim();
        if !orbit_protocol::is_provider_runtime_warning_body(rest) {
            return None;
        }
        warnings.push(rest);
    }
    if warnings.is_empty() {
        None
    } else {
        Some(warnings.join("\n"))
    }
}

pub(crate) fn format_autonomous_wakeup_notice(source: &str) -> String {
    let trimmed = source.trim();
    if let Some(rest) = trimmed.strip_prefix("waiting:") {
        let desc = rest.trim();
        return if desc.is_empty() {
            "Waiting for background task(s)".to_string()
        } else {
            format!("Waiting for {desc}")
        };
    }
    let cleaned = trimmed.replace('_', " ");
    if cleaned.is_empty() || cleaned.eq_ignore_ascii_case("background task") {
        "Resumed from background task".to_string()
    } else {
        format!("Resumed from {cleaned}")
    }
}

pub(crate) fn summarize_tool_detail(
    detail: &ToolCallDetail,
    highlight_diff: bool,
) -> (String, Vec<DiffFileView>) {
    match detail {
        ToolCallDetail::Shell { command, .. } => (format!("$ {command}"), Vec::new()),
        ToolCallDetail::FileRead { path, .. } => (format!("Read {path}"), Vec::new()),
        ToolCallDetail::FileEdit { path, unified_diff } => {
            let diffs = unified_diff
                .as_deref()
                .map(|raw| parse_unified_diff_capped(raw, 80, highlight_diff))
                .unwrap_or_default();
            (format!("Edit {path}"), diffs)
        }
        ToolCallDetail::Search { query, .. } => (format!("Search \"{query}\""), Vec::new()),
        ToolCallDetail::Subagent { role, .. } => (format!("Subagent · {role}"), Vec::new()),
        ToolCallDetail::Generic { tool_name, .. } => (tool_name.clone(), Vec::new()),
    }
}

pub(crate) fn slim_tool_detail_for_stage(detail: &ToolCallDetail) -> ToolCallDetail {
    const MAX_STAGE_DIFF_BYTES: usize = 8192;
    const MAX_STAGE_SHELL_PREVIEW_BYTES: usize = 8192;
    const MAX_STAGE_GENERIC_ARGS_BYTES: usize = 4096;

    match detail {
        ToolCallDetail::FileEdit { path, unified_diff } => ToolCallDetail::FileEdit {
            path: path.clone(),
            unified_diff: unified_diff.as_deref().map(|raw| {
                if raw.len() <= MAX_STAGE_DIFF_BYTES {
                    raw.to_string()
                } else {
                    let prefix = truncate_utf8_prefix(raw, MAX_STAGE_DIFF_BYTES);
                    format!("{prefix}\n... (truncated)")
                }
            }),
        },
        ToolCallDetail::Shell {
            command,
            cwd,
            exit_code,
            output_preview,
        } => ToolCallDetail::Shell {
            command: command.clone(),
            cwd: cwd.clone(),
            exit_code: *exit_code,
            output_preview: output_preview.as_deref().map(|raw| {
                if raw.len() <= MAX_STAGE_SHELL_PREVIEW_BYTES {
                    raw.to_string()
                } else {
                    let tail = truncate_utf8_tail(raw, MAX_STAGE_SHELL_PREVIEW_BYTES);
                    format!("... (truncated)\n{tail}")
                }
            }),
        },
        ToolCallDetail::Generic {
            tool_name,
            arguments_json,
        } => ToolCallDetail::Generic {
            tool_name: tool_name.clone(),
            arguments_json: if arguments_json.len() <= MAX_STAGE_GENERIC_ARGS_BYTES {
                arguments_json.clone()
            } else {
                let prefix = truncate_utf8_prefix(arguments_json, MAX_STAGE_GENERIC_ARGS_BYTES);
                format!("{prefix}\n... (truncated)")
            },
        },
        other => other.clone(),
    }
}

/// Reconciles `activity_state`, `foreground_phase`, `waiting_on`, `status_label`, and every
/// boolean compatibility flag on an `AgentCardView` from the single canonical state machine
/// (`orbit_protocol::resolve_agent_activity_state`). Shared by native `project_agent_card` and
/// WASM live-status / runtime-flag reconciliation so all clients stay 100% consistent.
pub fn reconcile_agent_card_activity(
    card: &mut AgentCardView,
    raw_has_pending_async_work: bool,
    has_running_subagents: bool,
    has_armed_conditional_timer: bool,
    has_active_goal: bool,
) {
    let archived = card.archived_at_rfc3339.is_some();
    let is_terminal_or_archived =
        archived || matches!(card.status, AgentStatus::Closed | AgentStatus::Error { .. });
    let combined_waiting = if is_terminal_or_archived {
        None
    } else {
        let mut w = card
            .waiting_on
            .unwrap_or_default()
            .merge_max(card.status.waiting_summary());
        if has_running_subagents && w.subagents == 0 {
            w.subagents = 1;
        }
        if has_armed_conditional_timer && w.timers == 0 {
            w.timers = 1;
        }
        if has_active_goal && w.goals == 0 {
            w.goals = 1;
        }
        (!w.is_empty()).then_some(w)
    };
    let raw_phase = if card.status.is_foreground_busy() && !is_terminal_or_archived {
        card.foreground_phase
    } else {
        None
    };
    let activity_state = orbit_protocol::resolve_agent_activity_state(
        &card.status,
        raw_phase,
        combined_waiting,
        archived,
    );
    let is_foreground_running = activity_state.is_foreground_running();
    let is_awaiting_permission =
        activity_state == orbit_protocol::AgentActivityState::AwaitingPermission;
    let effective_has_background_tasks = !is_terminal_or_archived
        && !is_foreground_running
        && combined_waiting.is_some_and(|w| w.background_tasks > 0);
    let effective_has_armed_timers =
        !is_terminal_or_archived && combined_waiting.is_some_and(|w| w.timers > 0);
    let effective_has_running_subagents =
        !is_terminal_or_archived && combined_waiting.is_some_and(|w| w.subagents > 0);
    let is_background_waiting = matches!(
        activity_state,
        orbit_protocol::AgentActivityState::WaitingForBackgroundTask
            | orbit_protocol::AgentActivityState::WaitingForTimer
    );
    let has_pending_async_work = !is_terminal_or_archived
        && (raw_has_pending_async_work
            || combined_waiting.is_some()
            || activity_state.is_waiting());

    card.session_tier = resolve_session_tier(
        card.background,
        card.parent_agent_id.as_deref(),
        &card.labels,
    );
    card.activity_state = activity_state;
    card.foreground_phase = raw_phase;
    card.status_label =
        activity_state.canonical_status_label(combined_waiting, card.status.active_wakeup_source());
    card.waiting_on = combined_waiting;
    card.is_running = is_foreground_running;
    card.is_foreground_running = is_foreground_running;
    card.is_background_waiting = is_background_waiting;
    card.has_background_tasks = effective_has_background_tasks;
    card.has_armed_timers = effective_has_armed_timers;
    card.has_running_subagents = effective_has_running_subagents;
    card.has_pending_async_work = has_pending_async_work;
    card.is_awaiting_permission = is_awaiting_permission;
    card.is_timer_waiting = card.is_timer_waiting();
    card.is_async_work_running = card.is_async_work_running();
    card.is_session_in_flight = card.is_session_in_flight();
    if !is_foreground_running {
        card.foreground_started_at_ms = None;
    }
}

pub fn project_agent_card(
    a: &AgentSummary,
    local_seen_seq: u64,
    local_pin: bool,
    has_running_subagents: bool,
    has_armed_conditional_timer: bool,
    has_active_goal: bool,
) -> AgentCardView {
    let effective_seen_seq = a.read_seq.max(local_seen_seq);
    let is_pinned = a.is_pinned || local_pin;
    let worktree_branch = a.labels.get("orbit.worktree_branch").cloned();
    let provider_label = if a.provider == ProviderKind::Acp {
        a.acp_agent_id
            .clone()
            .unwrap_or_else(|| a.provider.display_name().to_string())
    } else {
        a.provider.display_name().to_string()
    };
    let supports_fast_mode =
        crate::catalog::resolve_model_selection(&[], a.provider, a.model.as_deref(), a.effort)
            .supports_fast_mode;
    let mut card = AgentCardView {
        agent_id: a.agent_id.clone(),
        workspace_id: a.workspace_id.clone(),
        cwd: a.cwd.clone(),
        title: a.title.clone(),
        provider: a.provider,
        provider_label,
        model: a.model.clone(),
        effort: a.effort,
        fast_mode: a.fast_mode,
        mode: a.mode.clone(),
        status: a.status.clone(),
        session_tier: resolve_session_tier(a.background, a.parent_agent_id.as_deref(), &a.labels),
        activity_state: orbit_protocol::AgentActivityState::Idle,
        foreground_phase: a.foreground_phase,
        status_label: String::new(),
        is_running: false,
        is_foreground_running: false,
        is_background_waiting: false,
        is_timer_waiting: false,
        is_async_work_running: false,
        is_session_in_flight: false,
        supports_fast_mode,
        has_background_tasks: false,
        has_armed_timers: false,
        has_running_subagents: false,
        has_pending_async_work: false,
        waiting_on: a.waiting_on.filter(|w| !w.is_empty()),
        foreground_started_at_ms: a.foreground_started_at_ms,
        is_awaiting_permission: false,
        parent_agent_id: a.parent_agent_id.clone(),
        parent_host_id: a.parent_host_id.clone(),
        profile_id: a.profile_id.clone(),
        background: a.background,
        auto_archive: a.auto_archive,
        attention: a.attention,
        archived_at_rfc3339: a.archived_at.map(|ts| ts.to_rfc3339()),
        labels: a.labels.clone(),
        latest_seq: a.latest_seq,
        created_at_rfc3339: Some(a.created_at.to_rfc3339()),
        last_human_prompt_at_rfc3339: a.last_human_prompt_at.map(|ts| ts.to_rfc3339()),
        updated_at_rfc3339: a.updated_at.to_rfc3339(),
        is_pinned,
        seen_seq: effective_seen_seq,
        read_seq: a.read_seq,
        is_unread: false,
        queued_prompts: a
            .queued_prompts
            .iter()
            .cloned()
            .map(AgentQueuedPromptView::from)
            .collect(),
        rejected_queue_ids: Vec::new(),
        handle: a.handle.clone(),
        cluster_suggestion: a.cluster_suggestion.clone(),
        worktree_branch,
        task_summary: a.task_summary.clone(),
        forked_from_agent_id: a.forked_from_agent_id.clone(),
        forked_at_seq: a.forked_at_seq,
        acp_agent_id: a.acp_agent_id.clone(),
    };
    reconcile_agent_card_activity(
        &mut card,
        a.has_pending_async_work,
        has_running_subagents,
        has_armed_conditional_timer,
        has_active_goal,
    );
    let preserve_unread_attention = matches!(
        a.attention,
        AttentionState::ManualUnread | AttentionState::Error | AttentionState::Permission
    );
    // Preserve `AttentionState::Finished` even when `latest_seq == effective_seen_seq` so
    // deferred completions (e.g. background subagent/timer finishing after the user read the
    // foreground reply) still surface the blue dot. Stale in-flight `Finished` snapshots after
    // clicking a row are blocked by `PendingAgentReadGuard` until daemon `Ack`.
    let is_auto_unread = a.attention != AttentionState::None
        || (a.latest_seq > 0 && a.latest_seq > effective_seen_seq);
    card.is_unread = !a.agent_id.starts_with("opt_")
        && !card.is_running
        && (preserve_unread_attention || (!card.has_pending_async_work && is_auto_unread));
    card
}

pub fn project_timeline_items(
    events: &[TimelineEvent],
    cwd: Option<&str>,
) -> Vec<TimelineItemView> {
    project_timeline_items_with_context(
        events,
        cwd,
        &crate::stage::AgentMessageRenderContext::delegated(),
    )
}

pub fn project_timeline_items_for_agent(
    events: &[TimelineEvent],
    agent: Option<&AgentCardView>,
    host_agents: &[AgentCardView],
) -> Vec<TimelineItemView> {
    let ctx = crate::stage::AgentMessageRenderContext::from_agent_card(agent, host_agents);
    project_timeline_items_with_context(events, agent.map(|a| a.cwd.as_str()), &ctx)
}

pub fn project_timeline_items_with_context(
    events: &[TimelineEvent],
    cwd: Option<&str>,
    agent_message_ctx: &crate::stage::AgentMessageRenderContext,
) -> Vec<TimelineItemView> {
    let events = coalesce_timeline_slice(events);
    let (permissions, questions) = collect_resolved_gates(&events);
    let delivery = collect_delivery_updates(&events);
    let mut markdown = SettledMarkdownCache::new();
    let mut streaming = StreamingMarkdownCache::new();
    events
        .iter()
        .filter_map(|ev| {
            render_timeline_event_view_in_session(
                &ev.agent_id,
                cwd,
                ev,
                &permissions,
                &questions,
                &delivery,
                true,
                &mut markdown,
                &mut streaming,
                agent_message_ctx,
            )
        })
        .collect()
}

pub fn project_fleet_overview(
    revision: u64,
    mut hosts: Vec<HostCardView>,
    mut projects: Vec<ClientProjectView>,
    project_order: Vec<String>,
) -> FleetOverviewView {
    hosts.sort_by(|a, b| a.display_name.cmp(&b.display_name));
    projects.sort_by_key(|p| std::cmp::Reverse(p.updated_at_ms));
    let total_pending_approvals = hosts.iter().map(|h| h.pending_approval_count).sum();
    FleetOverviewView {
        revision,
        hosts,
        projects,
        project_order,
        total_pending_approvals,
        local_bootstrap: LocalBootstrapStatusView::default(),
    }
}

/// Target host path semantics for canonical Git `cwd` cache key normalization (R14-P1-4).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GitPathFlavor {
    /// Confirmed POSIX host (macOS / Linux): `\` is always a literal filename character and
    /// leading `//` collapses to `/` (matching the single-slash spelling of the same inode).
    Posix,
    /// Confirmed Windows host: `\` is a path separator and `\\server\share` / `//server/share`
    /// normalize identically to `//server/share`.
    Windows,
    /// No authoritative platform evidence: convert `\` to `/` ONLY on explicit Windows drive
    /// (`C:\...`) or backslash UNC (`\\server\share`) paths; NEVER convert `\` on `/` or `//`
    /// paths, and conservatively preserve leading `//` distinct from single `/`.
    Unknown,
}

fn is_windows_drive_path(path: &str) -> bool {
    let bytes = path.as_bytes();
    bytes.len() >= 2
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes.len() == 2 || bytes[2] == b'\\' || bytes[2] == b'/')
}

fn is_windows_backslash_unc(path: &str) -> bool {
    path.starts_with(r"\\")
}

fn is_double_slash_prefix(path: &str) -> bool {
    path.starts_with("//") && !path.starts_with("///")
}

fn normalize_slash_segments(raw: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for seg in raw.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        parts.push(seg);
    }
    parts.join("/")
}

/// Strictly normalize a host-local Git `cwd` cache key, inferring platform flavor only when
/// `authoritative_home_dir` provides explicit platform evidence (R13-P1-3 / R14-P1-4).
pub fn canonical_git_cwd_key(raw_cwd: &str, authoritative_home_dir: Option<&str>) -> String {
    let flavor = match authoritative_home_dir {
        Some(h) if is_windows_drive_path(h) || is_windows_backslash_unc(h) => {
            GitPathFlavor::Windows
        }
        Some(h) if h.starts_with('/') && !is_double_slash_prefix(h) => GitPathFlavor::Posix,
        _ => GitPathFlavor::Unknown,
    };
    canonical_git_cwd_key_for_flavor(raw_cwd, authoritative_home_dir, flavor)
}

/// Strictly normalize a host-local Git `cwd` cache key using explicit host path semantics:
/// - Collapses redundant `/` and `.` segments (e.g. `/repo/.` -> `/repo`, `/a/./b/` -> `/a/b`).
/// - Preserves trailing spaces and POSIX literal backslashes (never converting `\` on POSIX or
///   unknown-platform `/` / `//` paths; `\\server\share` & `C:\...` stay idempotent with
///   `//server/share` & `C:/...`).
/// - Expands `~` / `~/rel` **ONLY** when an explicit `authoritative_home_dir` is provided for the
///   host; otherwise keeps `~` / `~/rel` as its own isolated key and NEVER suffix-matches other
///   users' absolute directories.
pub fn canonical_git_cwd_key_for_flavor(
    raw_cwd: &str,
    authoritative_home_dir: Option<&str>,
    flavor: GitPathFlavor,
) -> String {
    if raw_cwd.is_empty() {
        return String::new();
    }

    let clean_home = authoritative_home_dir.and_then(|h| {
        if h.is_empty() {
            return None;
        }
        if h.starts_with('/') || is_windows_drive_path(h) || is_windows_backslash_unc(h) {
            Some(canonical_git_cwd_key_for_flavor(h, None, flavor))
        } else {
            None
        }
    });

    if raw_cwd == "~" {
        return clean_home.unwrap_or_else(|| "~".to_string());
    }
    if let Some(rest) = raw_cwd.strip_prefix("~/") {
        let is_win_home = flavor == GitPathFlavor::Windows
            || clean_home
                .as_deref()
                .is_some_and(|h| is_windows_drive_path(h) || is_double_slash_prefix(h));
        let norm_rest = if is_win_home {
            normalize_slash_segments(&rest.replace('\\', "/"))
        } else {
            normalize_slash_segments(rest)
        };
        if let Some(home) = clean_home {
            if norm_rest.is_empty() {
                return home;
            }
            if home == "/" || home.ends_with('/') {
                return format!("{home}{norm_rest}");
            }
            return format!("{home}/{norm_rest}");
        }
        return if norm_rest.is_empty() {
            "~".to_string()
        } else {
            format!("~/{norm_rest}")
        };
    }
    if let Some(rest) = raw_cwd.strip_prefix(r"~\")
        && let Some(home) = clean_home
        && (flavor == GitPathFlavor::Windows
            || is_windows_drive_path(&home)
            || is_double_slash_prefix(&home))
    {
        let norm_rest = normalize_slash_segments(&rest.replace('\\', "/"));
        if norm_rest.is_empty() {
            return home;
        }
        if home.ends_with('/') {
            return format!("{home}{norm_rest}");
        }
        return format!("{home}/{norm_rest}");
    }

    if flavor != GitPathFlavor::Posix && is_windows_drive_path(raw_cwd) {
        let converted = raw_cwd.replace('\\', "/");
        let drive = &converted[..2];
        let tail = normalize_slash_segments(&converted[2..]);
        return if tail.is_empty() {
            format!("{drive}/")
        } else {
            format!("{drive}/{tail}")
        };
    }

    if flavor != GitPathFlavor::Posix && is_windows_backslash_unc(raw_cwd) {
        let converted = raw_cwd.replace('\\', "/");
        let tail = normalize_slash_segments(converted.trim_start_matches('/'));
        return if tail.is_empty() {
            "//".to_string()
        } else {
            format!("//{tail}")
        };
    }

    if is_double_slash_prefix(raw_cwd) {
        return match flavor {
            GitPathFlavor::Posix => {
                // On confirmed POSIX hosts (Linux/macOS), `//tmp/aa\bb` addresses the same inode
                // as `/tmp/aa\bb` and `\` is ALWAYS a literal directory character.
                let tail = normalize_slash_segments(&raw_cwd[2..]);
                if tail.is_empty() {
                    "/".to_string()
                } else {
                    format!("/{tail}")
                }
            }
            GitPathFlavor::Windows => {
                let converted = raw_cwd.replace('\\', "/");
                let tail = normalize_slash_segments(converted.trim_start_matches('/'));
                if tail.is_empty() {
                    "//".to_string()
                } else {
                    format!("//{tail}")
                }
            }
            GitPathFlavor::Unknown => {
                // Without platform evidence, NEVER convert `\` to `/` (keeps POSIX `//tmp/aa\bb`
                // strictly distinct from `//tmp/aa/bb`) while preserving leading `//` so
                // previously normalized Windows UNC strings (`//server/share/dir`) stay idempotent.
                let tail = normalize_slash_segments(&raw_cwd[2..]);
                if tail.is_empty() {
                    "//".to_string()
                } else {
                    format!("//{tail}")
                }
            }
        };
    }

    if let Some(stripped) = raw_cwd.strip_prefix('/') {
        let tail = if flavor == GitPathFlavor::Windows {
            normalize_slash_segments(&stripped.replace('\\', "/"))
        } else {
            normalize_slash_segments(stripped)
        };
        return if tail.is_empty() {
            "/".to_string()
        } else {
            format!("/{tail}")
        };
    }

    let rel = if flavor == GitPathFlavor::Windows {
        normalize_slash_segments(&raw_cwd.replace('\\', "/"))
    } else {
        normalize_slash_segments(raw_cwd)
    };
    if rel.is_empty() { ".".to_string() } else { rel }
}

/// Normalize a cwd-relative Git path by stripping redundant `./` and empty path segments while
/// preserving every literal character (including leading/trailing spaces, `[...]`, and UTF-8).
pub fn normalize_git_rel_path(raw: &str) -> String {
    if raw.starts_with('/') {
        return raw.to_string();
    }
    let mut parts: Vec<&str> = Vec::new();
    for seg in raw.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        parts.push(seg);
    }
    parts.join("/")
}

pub fn canonical_git_rel_path(path: Option<&str>) -> Option<String> {
    let raw = path?;
    let norm = normalize_git_rel_path(raw);
    (!norm.is_empty()).then_some(norm)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitReviewView {
    pub revision: u64,
    pub host_id: String,
    pub cwd: String,
    pub status: Option<GitStatusSnapshot>,
    pub selected_path: Option<String>,
    #[serde(default)]
    pub staged: bool,
    #[serde(default)]
    pub diff_revision: u64,
    #[serde(default)]
    pub diff_in_flight: bool,
    #[serde(default)]
    pub status_revision: u64,
    #[serde(default)]
    pub status_identity_epoch: u64,
    #[serde(default)]
    pub status_reverify_pending: bool,
    #[serde(default)]
    pub cwd_identity_epoch: u64,
    #[serde(default)]
    pub last_diff_error_revision: u64,
    #[serde(default)]
    pub last_diff_error_status_revision: u64,
    pub raw_diff: String,
    pub diff_files: Vec<DiffFileView>,
}

pub fn project_git_review(
    rev: u64,
    host_id: &str,
    cwd: &str,
    path: Option<&str>,
    raw_diff: &str,
    status: Option<GitStatusSnapshot>,
) -> GitReviewView {
    project_git_review_for_mode_with_meta(
        rev, host_id, cwd, path, raw_diff, status, false, 0, false, 0, 0, false, 0, 0, 0,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn project_git_review_for_mode(
    rev: u64,
    host_id: &str,
    cwd: &str,
    path: Option<&str>,
    raw_diff: &str,
    status: Option<GitStatusSnapshot>,
    staged: bool,
    diff_revision: u64,
) -> GitReviewView {
    project_git_review_for_mode_with_meta(
        rev,
        host_id,
        cwd,
        path,
        raw_diff,
        status,
        staged,
        diff_revision,
        false,
        0,
        0,
        false,
        0,
        0,
        0,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn project_git_review_for_mode_with_in_flight(
    rev: u64,
    host_id: &str,
    cwd: &str,
    path: Option<&str>,
    raw_diff: &str,
    status: Option<GitStatusSnapshot>,
    staged: bool,
    diff_revision: u64,
    diff_in_flight: bool,
) -> GitReviewView {
    project_git_review_for_mode_with_meta(
        rev,
        host_id,
        cwd,
        path,
        raw_diff,
        status,
        staged,
        diff_revision,
        diff_in_flight,
        0,
        0,
        false,
        0,
        0,
        0,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn project_git_review_for_mode_with_meta(
    rev: u64,
    host_id: &str,
    cwd: &str,
    path: Option<&str>,
    raw_diff: &str,
    status: Option<GitStatusSnapshot>,
    staged: bool,
    diff_revision: u64,
    diff_in_flight: bool,
    status_revision: u64,
    status_identity_epoch: u64,
    status_reverify_pending: bool,
    cwd_identity_epoch: u64,
    last_diff_error_revision: u64,
    last_diff_error_status_revision: u64,
) -> GitReviewView {
    let diff_files = crate::render::parse_unified_diff(raw_diff);
    let capped_raw_diff = truncate_utf8_prefix(raw_diff, 32_768);
    GitReviewView {
        revision: rev,
        host_id: host_id.to_string(),
        cwd: cwd.to_string(),
        status,
        selected_path: path.map(ToOwned::to_owned),
        staged,
        diff_revision,
        diff_in_flight,
        status_revision,
        status_identity_epoch,
        status_reverify_pending,
        cwd_identity_epoch,
        last_diff_error_revision,
        last_diff_error_status_revision,
        raw_diff: capped_raw_diff,
        diff_files,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Utc;
    use orbit_protocol::{AgentStatus, AgentSummary, AttentionState, ProviderKind, SessionMode};

    fn make_agent(status: AgentStatus) -> AgentSummary {
        let now = Utc::now();
        AgentSummary {
            agent_id: "ag_vm".into(),
            workspace_id: "ws_1".into(),
            cwd: "/repo".into(),
            title: "VM Session".into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Auto,
            status,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 12,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::Finished,
            last_activity_at: Some(now),
            last_human_prompt_at: Some(now),
            queued_prompts: vec![],
            read_seq: 5,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        }
    }

    #[test]
    fn project_agent_card_splits_timer_and_bg_tasks_and_suppresses_premature_unread() {
        // 1. Timer-only wait: activity_state=WaitingForTimer, has_armed_timers=true, has_background_tasks=false, is_unread=false
        let timer_ag = make_agent(AgentStatus::Waiting {
            turn_id: Some("bgwait_t".into()),
            waiting_on: orbit_protocol::AgentWaitingSummary {
                timers: 1,
                ..Default::default()
            },
        });
        let timer_card = project_agent_card(&timer_ag, 5, false, false, false, false);
        assert_eq!(
            timer_card.activity_state,
            orbit_protocol::AgentActivityState::WaitingForTimer
        );
        assert!(!timer_card.is_running);
        assert!(!timer_card.has_background_tasks);
        assert!(timer_card.has_armed_timers);
        assert!(timer_card.is_background_waiting);
        assert!(timer_card.has_pending_async_work);
        assert!(!timer_card.is_unread);

        // 2. Blocking background command: activity_state=WaitingForBackgroundTask, has_background_tasks=true, has_armed_timers=false
        let bg_ag = make_agent(AgentStatus::Waiting {
            turn_id: Some("bgwait_c".into()),
            waiting_on: orbit_protocol::AgentWaitingSummary {
                background_tasks: 1,
                ..Default::default()
            },
        });
        let bg_card = project_agent_card(&bg_ag, 5, false, false, false, false);
        assert_eq!(
            bg_card.activity_state,
            orbit_protocol::AgentActivityState::WaitingForBackgroundTask
        );
        assert!(!bg_card.is_running);
        assert!(bg_card.has_background_tasks);
        assert!(!bg_card.has_armed_timers);
        assert!(bg_card.is_background_waiting);
        assert!(bg_card.has_pending_async_work);
        assert!(!bg_card.is_unread);

        // 2b. Subagent-only wait MUST NEVER leak into background tasks or is_background_waiting!
        let sub_ag = make_agent(AgentStatus::Waiting {
            turn_id: Some("bgwait_s".into()),
            waiting_on: orbit_protocol::AgentWaitingSummary {
                subagents: 2,
                ..Default::default()
            },
        });
        let sub_card = project_agent_card(&sub_ag, 5, false, false, false, false);
        assert_eq!(
            sub_card.activity_state,
            orbit_protocol::AgentActivityState::WaitingForSubagent
        );
        assert_eq!(sub_card.status_label, "Waiting for 2 subagents");
        assert!(!sub_card.is_running);
        assert!(sub_card.has_running_subagents);
        assert!(!sub_card.has_background_tasks);
        assert!(!sub_card.is_background_waiting);
        assert!(sub_card.has_pending_async_work);

        // 2c. Thinking vs Working foreground phases remain strictly separated
        let mut thinking_ag = make_agent(AgentStatus::Running {
            turn_id: "t_think".into(),
        });
        thinking_ag.foreground_phase = Some(orbit_protocol::ForegroundTurnPhase::Thinking);
        let thinking_card = project_agent_card(&thinking_ag, 5, false, false, false, false);
        assert_eq!(
            thinking_card.activity_state,
            orbit_protocol::AgentActivityState::Thinking
        );
        assert_eq!(thinking_card.status_label, "Thinking");
        assert!(thinking_card.is_foreground_running);

        let mut working_ag = make_agent(AgentStatus::Running {
            turn_id: "t_work".into(),
        });
        working_ag.foreground_phase = Some(orbit_protocol::ForegroundTurnPhase::Working);
        let working_card = project_agent_card(&working_ag, 5, false, false, false, false);
        assert_eq!(
            working_card.activity_state,
            orbit_protocol::AgentActivityState::Working
        );
        assert_eq!(working_card.status_label, "Working");
        assert!(working_card.is_foreground_running);

        // 3. Idle with daemon has_pending_async_work (grace window / FinishSubscription) or active goal -> suppressed unread
        let mut grace_ag = make_agent(AgentStatus::Idle);
        grace_ag.has_pending_async_work = true;
        let grace_card = project_agent_card(&grace_ag, 5, false, false, false, false);
        assert!(grace_card.has_pending_async_work);
        assert!(!grace_card.is_unread);

        let goal_card =
            project_agent_card(&make_agent(AgentStatus::Idle), 5, false, false, false, true);
        assert!(goal_card.has_pending_async_work);
        assert!(!goal_card.is_unread);

        // 4. ManualUnread is preserved even while timer-waiting
        let mut manual_timer = timer_ag;
        manual_timer.attention = AttentionState::ManualUnread;
        let manual_card = project_agent_card(&manual_timer, 12, false, false, false, false);
        assert!(manual_card.has_armed_timers);
        assert!(manual_card.is_unread);

        // 5. Genuinely settled Idle thread -> is_unread=true
        let settled_card = project_agent_card(
            &make_agent(AgentStatus::Idle),
            5,
            false,
            false,
            false,
            false,
        );
        assert!(!settled_card.has_pending_async_work);
        assert!(settled_card.is_unread);

        // 6. Genuine deferred `Finished` attention (even when `read_seq == latest_seq`) still lights unread dot.
        let mut deferred_finished = make_agent(AgentStatus::Idle);
        deferred_finished.latest_seq = 12;
        deferred_finished.read_seq = 12;
        deferred_finished.attention = AttentionState::Finished;
        let deferred_finished_card =
            project_agent_card(&deferred_finished, 12, false, false, false, false);
        assert!(deferred_finished_card.is_unread);
    }

    #[test]
    fn structured_waiting_on_drives_clear_labels_and_fixes_simultaneous_timer_plus_bg_task() {
        let now = Utc::now();
        let make_agent = |status: AgentStatus,
                          waiting_on: Option<orbit_protocol::AgentWaitingSummary>,
                          fg_ms: Option<i64>| AgentSummary {
            agent_id: "ag_w".into(),
            workspace_id: "ws_w".into(),
            cwd: "/repo".into(),
            title: "Waiting Test".into(),
            provider: ProviderKind::Antigravity,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 10,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: Some(now),
            queued_prompts: Vec::new(),
            read_seq: 10,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: waiting_on.is_some(),
            waiting_on,
            foreground_started_at_ms: fg_ms,
            foreground_phase: None,
        };

        // 1. Idle + timer-only waiting -> restrained timer state, NOT busy spinner.
        let timer_only = project_agent_card(
            &make_agent(
                AgentStatus::Idle,
                Some(orbit_protocol::AgentWaitingSummary {
                    timers: 2,
                    subagents: 0,
                    background_tasks: 0,
                    goals: 0,
                }),
                None,
            ),
            10,
            false,
            false,
            false,
            false,
        );
        assert_eq!(timer_only.status_label, "Waiting for 2 timers");
        assert!(!timer_only.is_running);
        assert!(!timer_only.is_foreground_running);
        assert!(timer_only.is_timer_waiting());
        assert!(!timer_only.is_async_work_running());

        // 2. Simultaneous timer + background task -> MUST remain `is_async_work_running() == true`!
        let timer_and_bg = project_agent_card(
            &make_agent(
                AgentStatus::Idle,
                Some(orbit_protocol::AgentWaitingSummary {
                    timers: 1,
                    subagents: 0,
                    background_tasks: 1,
                    goals: 0,
                }),
                None,
            ),
            10,
            false,
            false,
            false,
            false,
        );
        assert_eq!(
            timer_and_bg.status_label,
            "Waiting for 1 background task, 1 timer"
        );
        assert!(timer_and_bg.has_armed_timers);
        assert!(timer_and_bg.has_background_tasks);
        assert!(
            timer_and_bg.is_async_work_running(),
            "simultaneous timer + background task MUST stay async-work-running"
        );

        // 3. Running turn preserves foreground_started_at_ms; Idle clears it.
        let running = project_agent_card(
            &make_agent(
                AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                None,
                Some(1_700_000_050_000),
            ),
            10,
            false,
            false,
            false,
            false,
        );
        assert!(running.is_foreground_running);
        assert_eq!(running.foreground_started_at_ms, Some(1_700_000_050_000));

        let idle_clean = project_agent_card(
            &make_agent(AgentStatus::Idle, None, Some(1_700_000_050_000)),
            10,
            false,
            false,
            false,
            false,
        );
        assert!(!idle_clean.is_foreground_running);
        assert_eq!(idle_clean.status_label, "Idle");
        assert_eq!(idle_clean.foreground_started_at_ms, None);

        // 4. Running turn WITH concurrent open background task MUST remain foreground-running,
        //    keep `foreground_started_at_ms`, NOT flip into passive `has_background_tasks` /
        //    `is_background_waiting`, and preserve structured `waiting_on` + `has_pending_async_work`!
        let running_with_bg = project_agent_card(
            &make_agent(
                AgentStatus::Running {
                    turn_id: "t_fg_bg".into(),
                },
                Some(orbit_protocol::AgentWaitingSummary {
                    timers: 0,
                    subagents: 0,
                    background_tasks: 1,
                    goals: 0,
                }),
                Some(1_700_000_099_000),
            ),
            10,
            false,
            false,
            false,
            false,
        );
        assert!(running_with_bg.is_running);
        assert!(
            running_with_bg.is_foreground_running,
            "Running turn with concurrent bg task must stay foreground-running"
        );
        assert!(
            !running_with_bg.is_background_waiting,
            "Running turn must not be classified as passive background-waiting"
        );
        assert!(
            !running_with_bg.has_background_tasks,
            "has_background_tasks represents passive background waiting and must stay false while Running"
        );
        assert_eq!(
            running_with_bg.foreground_started_at_ms,
            Some(1_700_000_099_000),
            "foreground_started_at_ms must be preserved when Running concurrently with bg task"
        );
        assert!(running_with_bg.has_pending_async_work);
        assert_eq!(
            running_with_bg.waiting_on,
            Some(orbit_protocol::AgentWaitingSummary {
                timers: 0,
                subagents: 0,
                background_tasks: 1,
                goals: 0,
            })
        );
    }

    #[test]
    fn settled_markdown_cache_content_hash_prevents_same_length_collision_and_evicts_half() {
        let mut cache = SettledMarkdownCache::new();
        let blocks_a = cache.get_or_insert_with("ag_1", 7, "hello world", || {
            crate::render::parse_markdown_blocks("hello world", false)
        });
        // Same `(agent_id, seq, len)` with mutated text MUST NOT collide and serve stale AST!
        let blocks_b = cache.get_or_insert_with("ag_1", 7, "HELLO_WORLD", || {
            crate::render::parse_markdown_blocks("HELLO_WORLD", false)
        });
        assert_ne!(
            blocks_a, blocks_b,
            "same-length in-place edit at same (agent_id, seq) must not hit stale markdown cache"
        );
        assert_eq!(
            blocks_b,
            crate::render::parse_markdown_blocks("HELLO_WORLD", false)
        );

        // Overflowing SETTLED_MARKDOWN_CACHE_CAP must evict oldest half, NEVER `.clear()` to 0.
        for i in 0..(SETTLED_MARKDOWN_CACHE_CAP + 50) {
            let text = format!("settled paragraph #{i}");
            let _ = cache.get_or_insert_with("ag_cap", i as u64, &text, || {
                crate::render::parse_markdown_blocks(&text, false)
            });
        }
        assert!(
            cache.len() <= SETTLED_MARKDOWN_CACHE_CAP,
            "settled cache exceeded cap: {}",
            cache.len()
        );
        assert!(
            cache.len() >= SETTLED_MARKDOWN_CACHE_CAP / 2,
            "settled cache should evict half rather than clearing all entries (len={})",
            cache.len()
        );
    }

    #[test]
    fn streaming_markdown_cache_incremental_prefix_matches_full_parse_and_bounds_cap() {
        let mut cache = StreamingMarkdownCache::new();
        let full_doc = concat!(
            "# Streaming Heading\n\n",
            "First settled paragraph with `inline_code` and **bold**.\n\n",
            "```rust\nfn demo(x: i32) -> i32 {\n    x + 1\n}\n```\n\n",
            "$$\nE = mc^2\n$$\n\n",
            "- bullet one\n- bullet two\n\n",
            "Final streaming tail paragraph still growing..."
        );

        // Feed incremental token slices across paragraph, fence, math, and list boundaries.
        let mut prefix = String::new();
        let stream_key = ("ag_stream".to_string(), "msg_42".to_string());
        for chunk in full_doc.as_bytes().chunks(13) {
            let piece = std::str::from_utf8(chunk).expect("ascii test doc");
            prefix.push_str(piece);
            let cached_blocks = cache.parse_or_update(stream_key.clone(), &prefix);
            let fresh_blocks = crate::render::parse_markdown_blocks(&prefix, true);
            assert_eq!(
                cached_blocks,
                fresh_blocks,
                "incremental streaming parse diverged from full parse at prefix len {}",
                prefix.len()
            );
        }
        assert!(
            cache.incremental_tail_parses > 0,
            "multi-block streaming must hit incremental tail parse fast path"
        );

        // Long flat bullet list without blank lines must also advance settled split incrementally
        // and produce identical blocks to full parse at every chunk boundary.
        let bullet_doc = (1..=16)
            .map(|i| format!("- Item #{i} with [file{i}.rs](file:///tmp/file{i}.rs)\n"))
            .collect::<String>();
        let bullet_key = ("ag_bullets".to_string(), "msg_99".to_string());
        let mut bullet_prefix = String::new();
        for chunk in bullet_doc.as_bytes().chunks(17) {
            let piece = std::str::from_utf8(chunk).expect("ascii bullet doc");
            bullet_prefix.push_str(piece);
            let cached_blocks = cache.parse_or_update(bullet_key.clone(), &bullet_prefix);
            let fresh_blocks = crate::render::parse_markdown_blocks(&bullet_prefix, true);
            assert_eq!(
                cached_blocks,
                fresh_blocks,
                "bullet list incremental parse diverged at len {}",
                bullet_prefix.len()
            );
        }
        assert!(
            find_settled_streaming_split(&bullet_doc) > 0,
            "long flat unordered list must advance settled split without blank lines"
        );

        // Verify bounded eviction above STREAMING_MARKDOWN_CACHE_CAP without clearing to 0.
        for i in 0..(STREAMING_MARKDOWN_CACHE_CAP + 20) {
            let _ = cache.parse_or_update(
                (format!("ag_{i}"), format!("msg_{i}")),
                &format!("para {i}\n\ntail {i}"),
            );
        }
        assert!(cache.len() <= STREAMING_MARKDOWN_CACHE_CAP);
        assert!(cache.len() >= STREAMING_MARKDOWN_CACHE_CAP / 2);
    }

    #[test]
    fn fnv1a_64_continue_and_streaming_utf8_tail_scan_match_full_parse() {
        let joined =
            "你好世界 — streaming UTF-8 paragraph\n\n```swift\nlet x = 42\n```\n\n尾部继续输出…";
        let split = "你好世界 — streaming UTF-8 paragraph\n\n".len();
        let seed = crate::render::fnv1a_64(&joined.as_bytes()[..split]);
        let continued = crate::render::fnv1a_64_continue(seed, &joined.as_bytes()[split..]);
        assert_eq!(continued, crate::render::fnv1a_64(joined.as_bytes()));

        let mut cache = StreamingMarkdownCache::new();
        let key = ("ag_utf8".to_string(), "msg_utf8".to_string());
        let mut prefix = String::new();
        for ch in joined.chars() {
            prefix.push(ch);
            let cached = cache.parse_or_update(key.clone(), &prefix);
            let fresh = crate::render::parse_markdown_blocks(&prefix, true);
            assert_eq!(
                cached,
                fresh,
                "UTF-8 incremental tail scan diverged at len {}",
                prefix.len()
            );
        }
        assert!(cache.incremental_tail_parses > 0);
    }

    #[test]
    fn shared_streaming_markdown_cache_parses_unlocked_and_prevents_stale_regression() {
        let shared = std::sync::Arc::new(std::sync::Mutex::new(StageMarkdownCaches::default()));
        let doc = "First paragraph.\n\n```rust\nfn work() -> usize { 7 }\n```\n\nTrailing streaming summary...";

        std::thread::scope(|scope| {
            for worker in 0..4 {
                let shared = std::sync::Arc::clone(&shared);
                scope.spawn(move || {
                    let mut cache_ref = super::MarkdownCacheAccess::Shared(&shared);
                    let key = (format!("ag_worker_{worker}"), "item_1".to_string());
                    let mut prefix = String::new();
                    for (idx, chunk) in doc.as_bytes().chunks(11).enumerate() {
                        prefix.push_str(std::str::from_utf8(chunk).expect("ascii"));
                        let blocks = cache_ref.parse_or_update_streaming(
                            key.clone(),
                            (1, (idx + 1) as u64),
                            &prefix,
                        );
                        let expected = crate::render::parse_markdown_blocks(&prefix, true);
                        assert_eq!(blocks, expected);
                    }
                });
            }
        });

        {
            let guard = shared.lock().expect("lock");
            assert!(
                guard.streaming.incremental_tail_parses > 0,
                "shared unlocked streaming cache must hit incremental tail fast path"
            );
        }

        // 1. Out-of-order stale frame (lower `(epoch, seq)`) returns exact blocks for its input
        //    without overwriting the fresher frame already committed in the cache — even if the
        //    stale frame was longer (e.g. before thinking-tag stripping at a higher `seq`).
        let mut cache_ref = super::MarkdownCacheAccess::Shared(&shared);
        let race_key = ("ag_race".to_string(), "item_race".to_string());
        let newer_shorter = "Settled heading\n\nHello";
        let older_longer = "Settled heading\n\nHello <thinking>internal</thinking>";
        let newer_blocks =
            cache_ref.parse_or_update_streaming(race_key.clone(), (1, 11), newer_shorter);
        let older_blocks =
            cache_ref.parse_or_update_streaming(race_key.clone(), (1, 10), older_longer);
        assert_eq!(
            older_blocks,
            crate::render::parse_markdown_blocks(older_longer, true)
        );
        {
            let guard = shared.lock().expect("lock");
            let stored = guard.streaming.entries.get(&race_key).expect("entry");
            assert_eq!(stored.version, (1, 11));
            assert_eq!(stored.full_len, newer_shorter.len());
            let mut stored_blocks = stored.settled_blocks.clone();
            stored_blocks.extend(stored.tail_blocks.clone());
            assert_eq!(stored_blocks, newer_blocks);
        }

        // 2. Rewind (`epoch` bump from 1 -> 2) with shorter initial text immediately replaces the
        //    pre-rewind entry rather than pinning the longer stale entry.
        let post_rewind = "Fresh";
        let post_rewind_blocks =
            cache_ref.parse_or_update_streaming(race_key.clone(), (2, 1), post_rewind);
        let guard = shared.lock().expect("lock");
        let stored = guard.streaming.entries.get(&race_key).expect("entry");
        assert_eq!(stored.version, (2, 1));
        assert_eq!(stored.full_len, post_rewind.len());
        let mut stored_blocks = stored.settled_blocks.clone();
        stored_blocks.extend(stored.tail_blocks.clone());
        assert_eq!(stored_blocks, post_rewind_blocks);
    }
}
