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
            is_local: false,
            mesh_participate: true,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FleetOverviewView {
    pub revision: u64,
    pub total_pending_approvals: u32,
    pub hosts: Vec<HostCardView>,
    pub projects: Vec<ClientProjectView>,
    #[serde(default)]
    pub project_order: Vec<String>,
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
    pub status_label: String,
    pub is_running: bool,
    #[serde(default)]
    pub is_foreground_running: bool,
    #[serde(default)]
    pub is_background_waiting: bool,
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

    /// True when the agent has an armed timer/schedule while not running in the foreground.
    #[must_use]
    pub fn is_timer_waiting(&self) -> bool {
        !self.is_foreground_running && self.has_armed_timers
    }

    /// True when the agent has active non-timer asynchronous work in flight (running subagents,
    /// blocking background command tasks, cross-host finish subscriptions, active goals, or the
    /// daemon's post-subagent handoff grace window).
    #[must_use]
    pub fn is_async_work_running(&self) -> bool {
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
        self.is_foreground_running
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
    pub qa_verdicts_by_agent: HashMap<String, QaVerdictRecord>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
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

pub(crate) fn coalesce_or_push_timeline(
    list: &mut Vec<TimelineEvent>,
    mut incoming: TimelineEvent,
) -> usize {
    let active_end = list
        .iter()
        .position(is_pending_optimistic_prompt)
        .unwrap_or(list.len());
    let precedes_incoming =
        |ev: &TimelineEvent| -> bool { ev.seq > 0 && (incoming.seq == 0 || ev.seq < incoming.seq) };

    let turn_start_idx = list[..active_end]
        .iter()
        .rposition(|ev| {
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
        list[seg_start_idx - 1].seq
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
                // Replace optimistic `seq == 0` UserPrompt with matching message_id first, then text
                if !inc_mid.is_empty()
                    && let Some((idx, opt_slot)) = list.iter_mut().enumerate().find(|(_, ev)| {
                        ev.seq == 0
                            && matches!(
                                &ev.payload,
                                TimelinePayload::UserPrompt { message_id, .. } if message_id == inc_mid
                            )
                    })
                {
                    *opt_slot = incoming;
                    return idx;
                }
                if let Some((idx, opt_slot)) = list.iter_mut().enumerate().find(|(_, ev)| {
                    ev.seq == 0
                        && matches!(
                            &ev.payload,
                            TimelinePayload::UserPrompt { text, .. } if text.trim() == inc_text.trim()
                        )
                }) {
                    *opt_slot = incoming;
                    return idx;
                }
            }
            if !inc_mid.is_empty()
                && let Some((idx, dup_slot)) = list.iter_mut().enumerate().find(|(_, ev)| {
                    matches!(
                        &ev.payload,
                        TimelinePayload::UserPrompt { message_id, .. } if message_id == inc_mid
                    )
                })
            {
                *dup_slot = incoming;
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
                            &prev_ev.payload,
                            TimelinePayload::AssistantMessage { item_id: existing_id, .. }
                                if existing_id == &effective_id
                        )
                    })
                {
                    *prev = incoming;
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
                                &prev_ev.payload,
                                TimelinePayload::AssistantMessage { item_id: existing_id, .. }
                                    if strip_segment_scope(existing_id) == raw_id
                            )
                        })
                {
                    if idx >= seg_start_idx {
                        *prev = incoming;
                    } else if let TimelinePayload::AssistantMessage {
                        text: prev_text,
                        streaming: prev_streaming,
                        ..
                    } = &mut prev.payload
                    {
                        // Cross-segment / cross-turn in-place update: preserve original slot
                        // before any later UserPrompt/ToolCall and settle streaming cleanly.
                        if incoming.seq == 0 || prev.seq == 0 || incoming.seq >= prev.seq {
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
                            &prev_ev.payload,
                            TimelinePayload::AssistantThinking { item_id: existing_id, .. }
                                if existing_id == &effective_id
                        )
                    })
                {
                    *prev = incoming;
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
                                &prev_ev.payload,
                                TimelinePayload::AssistantThinking { item_id: existing_id, .. }
                                    if strip_segment_scope(existing_id) == raw_id
                            )
                        })
                {
                    if idx >= seg_start_idx {
                        *prev = incoming;
                    } else if let TimelinePayload::AssistantThinking {
                        text: prev_text, ..
                    } = &mut prev.payload
                        && (incoming.seq == 0 || prev.seq == 0 || incoming.seq >= prev.seq)
                        && (!text.is_empty() || prev_text.is_empty())
                    {
                        *prev_text = std::mem::take(text);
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
                        &prev_ev.payload,
                        TimelinePayload::ToolCall { call_id: existing_id, .. }
                            if existing_id == &target_call_id
                    )
                })
            {
                let preserved_ts = if prev.timestamp <= incoming.timestamp {
                    prev.timestamp
                } else {
                    incoming.timestamp
                };
                incoming.payload =
                    orbit_protocol::merge_tool_call_payload(prev.payload.clone(), incoming.payload);
                incoming.timestamp = preserved_ts;
                *prev = incoming;
                return turn_start_idx + rel_idx;
            }
        }
        _ => {}
    }

    if incoming.seq > 0 {
        if let Some((idx, same_seq)) = list
            .iter_mut()
            .enumerate()
            .find(|(_, e)| e.seq == incoming.seq)
        {
            *same_seq = incoming;
            return idx;
        }
        if let Some(first_opt_idx) = list.iter().position(is_pending_optimistic_prompt) {
            list.insert(first_opt_idx, incoming);
            return first_opt_idx;
        }
    }
    list.push(incoming);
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

pub(crate) fn collect_delivery_updates(
    events: &[TimelineEvent],
) -> HashMap<String, AgentMessageDeliveryFold> {
    let mut map: HashMap<String, AgentMessageDeliveryFold> = HashMap::new();
    for ev in events {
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

pub(crate) fn collect_resolved_gates(events: &[TimelineEvent]) -> ResolvedGatesMap {
    let mut all_resolved_perms: HashMap<String, String> = HashMap::new();
    let mut all_resolved_questions: HashMap<String, Vec<Vec<String>>> = HashMap::new();
    for ev in events {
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

#[allow(clippy::too_many_arguments)]
pub(crate) fn render_timeline_event_view(
    agent_id: &str,
    agent_cwd: Option<&str>,
    ev: &TimelineEvent,
    all_resolved_perms: &HashMap<String, String>,
    all_resolved_questions: &HashMap<String, Vec<Vec<String>>>,
    delivery_updates: &HashMap<String, AgentMessageDeliveryFold>,
    highlight_diff: bool,
    markdown_cache: &mut HashMap<(String, u64, usize), Vec<RichBlockView>>,
    streaming_markdown_cache: &mut HashMap<(String, String), (usize, Vec<RichBlockView>)>,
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
            let key = (agent_id.to_string(), ev.seq, parse_src.len());
            if markdown_cache.len() > 2048 {
                markdown_cache.clear();
            }
            let blocks = markdown_cache
                .entry(key)
                .or_insert_with(|| {
                    crate::render::parse_markdown_blocks_with_math(parse_src, false, false)
                })
                .clone();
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
                let blocks = match streaming_markdown_cache.get(&slot_key) {
                    Some((cached_len, cached_blocks)) if *cached_len == text.len() => {
                        cached_blocks.clone()
                    }
                    _ => {
                        let parsed = parse_markdown_blocks(text, true);
                        if streaming_markdown_cache.len() > 64 {
                            streaming_markdown_cache.clear();
                        }
                        streaming_markdown_cache.insert(slot_key, (text.len(), parsed.clone()));
                        parsed
                    }
                };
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
                if !item_id.is_empty() {
                    streaming_markdown_cache.remove(&(agent_id.to_string(), item_id.clone()));
                }
                let key = (agent_id.to_string(), ev.seq, text.len());
                if markdown_cache.len() > 2048 {
                    markdown_cache.clear();
                }
                let blocks = markdown_cache
                    .entry(key)
                    .or_insert_with(|| parse_markdown_blocks(text, false))
                    .clone();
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
            let key = (agent_id.to_string(), ev.seq, parse_src.len());
            if markdown_cache.len() > 2048 {
                markdown_cache.clear();
            }
            let blocks = markdown_cache
                .entry(key)
                .or_insert_with(|| {
                    crate::render::parse_markdown_blocks_with_math(parse_src, false, false)
                })
                .clone();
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
            let (visibility, clean_text) = crate::stage::classify_agent_message(
                *kind,
                text,
                display_event.as_deref(),
                permission_context.is_some(),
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
        } => {
            // `waiting:*` transitions represent passive background-task wait state, not a new
            // wakeup boundary: the stage's trailing live indicator already renders
            // `Waiting for N background tasks…` directly from `currentAgent.status_label`, so
            // emitting a `WakeupDivider` here would duplicate the exact same text right above it.
            if source.trim().starts_with("waiting:") {
                None
            } else {
                Some(TimelineItemView::Notice {
                    seq: ev.seq,
                    turn_id,
                    level: "wakeup".into(),
                    message: format_autonomous_wakeup_notice(source),
                    retry: None,
                    timestamp_ms: ts_ms,
                })
            }
        }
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

pub fn project_agent_card(
    a: &AgentSummary,
    local_seen_seq: u64,
    local_pin: bool,
    has_running_subagents: bool,
    has_armed_conditional_timer: bool,
    has_active_goal: bool,
) -> AgentCardView {
    let (
        mut status_label,
        is_running,
        raw_has_background_tasks,
        has_provider_timer_wait,
        is_awaiting_permission,
    ) = match &a.status {
        AgentStatus::Initializing => ("Starting".to_string(), true, false, false, false),
        AgentStatus::Idle => ("Idle".to_string(), false, false, false, false),
        AgentStatus::Running { .. } => ("Working".to_string(), true, false, false, false),
        AgentStatus::AutonomousWakeup { source, .. } => {
            if let Some(rest) = source.trim().strip_prefix("waiting:") {
                let desc = rest.trim();
                let label = if desc.is_empty() {
                    "Waiting for background tasks".to_string()
                } else if desc.to_ascii_lowercase().starts_with("waiting") {
                    desc.to_string()
                } else {
                    format!("Waiting for {desc}")
                };
                if a.status.is_timer_only_waiting() {
                    (label, false, false, true, false)
                } else {
                    (label, false, true, false, false)
                }
            } else {
                (format!("Waking ({source})"), true, false, false, false)
            }
        }
        AgentStatus::AwaitingPermission { .. } => {
            ("Needs approval".to_string(), false, false, false, true)
        }
        AgentStatus::Error { .. } => ("Error".to_string(), false, false, false, false),
        AgentStatus::Closed => ("Closed".to_string(), false, false, false, false),
    };
    let is_terminal_or_archived = a.archived_at.is_some()
        || matches!(a.status, AgentStatus::Closed | AgentStatus::Error { .. });
    let waiting_on = if is_terminal_or_archived {
        None
    } else {
        a.waiting_on.filter(|w| !w.is_empty())
    };
    let has_background_tasks = !is_terminal_or_archived
        && !is_running
        && (raw_has_background_tasks || waiting_on.is_some_and(|w| w.background_tasks > 0));
    let has_armed_timers = !is_terminal_or_archived
        && (has_provider_timer_wait
            || has_armed_conditional_timer
            || waiting_on.is_some_and(|w| w.timers > 0));
    let has_running_subagents = !is_terminal_or_archived
        && (has_running_subagents || waiting_on.is_some_and(|w| w.subagents > 0));
    let has_active_goal =
        !is_terminal_or_archived && (has_active_goal || waiting_on.is_some_and(|w| w.goals > 0));
    if matches!(a.status, AgentStatus::Idle)
        && let Some(w) = waiting_on
        && let Some(wl) = w.waiting_label()
    {
        status_label = wl;
    }
    let has_pending_async_work = !is_terminal_or_archived
        && (a.has_pending_async_work
            || waiting_on.is_some()
            || has_running_subagents
            || has_background_tasks
            || has_armed_timers
            || has_active_goal);
    let effective_seen_seq = a.read_seq.max(local_seen_seq);
    let is_pinned = a.is_pinned || local_pin;
    let preserve_unread_attention = matches!(
        a.attention,
        AttentionState::ManualUnread | AttentionState::Error | AttentionState::Permission
    );
    let is_auto_unread = a.attention != AttentionState::None
        || (a.latest_seq > 0 && a.latest_seq > effective_seen_seq);
    let is_unread = !a.agent_id.starts_with("opt_")
        && !is_running
        && (preserve_unread_attention || (!has_pending_async_work && is_auto_unread));
    let worktree_branch = a.labels.get("orbit.worktree_branch").cloned();
    let provider_label = if a.provider == ProviderKind::Acp {
        a.acp_agent_id
            .clone()
            .unwrap_or_else(|| a.provider.display_name().to_string())
    } else {
        a.provider.display_name().to_string()
    };
    let is_background_waiting = !is_running
        && (has_background_tasks
            || has_provider_timer_wait
            || status_label
                .trim()
                .to_ascii_lowercase()
                .starts_with("waiting"));
    let is_foreground_running = is_running;
    let foreground_started_at_ms = if is_foreground_running {
        a.foreground_started_at_ms
    } else {
        None
    };
    let supports_fast_mode =
        crate::catalog::resolve_model_selection(&[], a.provider, a.model.as_deref(), a.effort)
            .supports_fast_mode;
    AgentCardView {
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
        status_label,
        is_running,
        is_foreground_running,
        is_background_waiting,
        supports_fast_mode,
        has_background_tasks,
        has_armed_timers,
        has_running_subagents,
        has_pending_async_work,
        waiting_on,
        foreground_started_at_ms,
        is_awaiting_permission,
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
        is_unread,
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
    }
}

pub fn project_timeline_items(
    events: &[TimelineEvent],
    cwd: Option<&str>,
) -> Vec<TimelineItemView> {
    let events = coalesce_timeline_slice(events);
    let (permissions, questions) = collect_resolved_gates(&events);
    let delivery = collect_delivery_updates(&events);
    let mut markdown = HashMap::new();
    let mut streaming = HashMap::new();
    events
        .iter()
        .filter_map(|ev| {
            render_timeline_event_view(
                &ev.agent_id,
                cwd,
                ev,
                &permissions,
                &questions,
                &delivery,
                true,
                &mut markdown,
                &mut streaming,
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
        }
    }

    #[test]
    fn project_agent_card_splits_timer_and_bg_tasks_and_suppresses_premature_unread() {
        // 1. Timer-only wait: has_armed_timers=true, has_background_tasks=false, is_unread=false
        let timer_ag = make_agent(AgentStatus::AutonomousWakeup {
            turn_id: "bgwait_t".into(),
            source: "waiting:1 timer".into(),
        });
        let timer_card = project_agent_card(&timer_ag, 5, false, false, false, false);
        assert!(!timer_card.is_running);
        assert!(!timer_card.has_background_tasks);
        assert!(timer_card.has_armed_timers);
        assert!(timer_card.is_background_waiting);
        assert!(timer_card.has_pending_async_work);
        assert!(!timer_card.is_unread);

        // 2. Blocking background command: has_background_tasks=true, has_armed_timers=false, is_unread=false
        let bg_ag = make_agent(AgentStatus::AutonomousWakeup {
            turn_id: "bgwait_c".into(),
            source: "waiting:1 background task".into(),
        });
        let bg_card = project_agent_card(&bg_ag, 5, false, false, false, false);
        assert!(!bg_card.is_running);
        assert!(bg_card.has_background_tasks);
        assert!(!bg_card.has_armed_timers);
        assert!(bg_card.is_background_waiting);
        assert!(bg_card.has_pending_async_work);
        assert!(!bg_card.is_unread);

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
}
