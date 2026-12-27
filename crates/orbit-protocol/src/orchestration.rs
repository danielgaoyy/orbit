//! Orchestration domain models for multi-agent delegation, durable finish watches,
//! agent profiles, cron schedules & heartbeats, worktree scripts/services, connected hosts,
//! and provider-native subagent observability.

use std::collections::{BTreeSet, HashMap};

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::{ProviderKind, ReasoningEffort, SessionMode, TimelinePayload, ToolCallDetail};

/// Reserved agent label storing the logical Mesh / Fleet partition identifier.
pub const LABEL_MESH_ID: &str = "orbit.mesh_id";
/// Reserved agent label storing an optional comma-separated host allowlist within `orbit.mesh_id`.
pub const LABEL_MESH_HOSTS: &str = "orbit.mesh_hosts";

/// Monotonically attenuable execution scope isolating an agent's cross-host discovery and RPCs
/// strictly within one logical user/session Mesh.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MeshScope {
    pub mesh_id: String,
    /// Empty means any enabled member inside `mesh_id`; non-empty restricts routing strictly to
    /// the specified `host_id`s inside `mesh_id`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub allowed_host_ids: Vec<String>,
}

impl MeshScope {
    /// Construct a normalized [`MeshScope`] (trims `mesh_id`, trims/deduplicates/sorts `allowed_host_ids`).
    /// Returns `None` if `mesh_id` is empty after trimming.
    pub fn new(
        mesh_id: impl Into<String>,
        allowed_host_ids: impl IntoIterator<Item = String>,
    ) -> Option<Self> {
        let raw_id = mesh_id.into();
        let clean_id = raw_id.trim();
        if clean_id.is_empty() {
            return None;
        }
        let clean_hosts: BTreeSet<String> = allowed_host_ids
            .into_iter()
            .map(|h| h.trim().to_string())
            .filter(|h| !h.is_empty())
            .collect();
        Some(Self {
            mesh_id: clean_id.to_string(),
            allowed_host_ids: clean_hosts.into_iter().collect(),
        })
    }

    /// Returns `true` when `host_id` is allowed under this scope (empty allowlist permits all
    /// hosts inside `mesh_id`).
    pub fn allows_host(&self, host_id: &str) -> bool {
        let target = host_id.trim();
        !target.is_empty()
            && (self.allowed_host_ids.is_empty()
                || self.allowed_host_ids.iter().any(|h| h.trim() == target))
    }

    /// Monotonically attenuate `self` against an optional requested child scope.
    /// Rejects any attempt to switch `mesh_id` or produce an empty host intersection.
    pub fn attenuate(&self, requested: Option<&MeshScope>) -> Result<MeshScope, String> {
        let base = Self::new(self.mesh_id.clone(), self.allowed_host_ids.clone())
            .ok_or_else(|| "parent mesh_scope has an empty mesh_id".to_string())?;
        let Some(req_raw) = requested else {
            return Ok(base);
        };
        let req = Self::new(req_raw.mesh_id.clone(), req_raw.allowed_host_ids.clone())
            .ok_or_else(|| "requested mesh_scope has an empty mesh_id".to_string())?;
        if req.mesh_id != base.mesh_id {
            return Err(format!(
                "mesh_scope violation: cannot switch mesh from `{}` to `{}`",
                base.mesh_id, req.mesh_id
            ));
        }
        if base.allowed_host_ids.is_empty() {
            return Ok(req);
        }
        if req.allowed_host_ids.is_empty() {
            return Ok(base);
        }
        let base_set: BTreeSet<&str> = base.allowed_host_ids.iter().map(String::as_str).collect();
        let intersection: Vec<String> = req
            .allowed_host_ids
            .into_iter()
            .filter(|h| base_set.contains(h.as_str()))
            .collect();
        if intersection.is_empty() {
            return Err(format!(
                "mesh_scope violation: host allowlist intersection is empty within `{}`",
                base.mesh_id
            ));
        }
        Ok(MeshScope {
            mesh_id: base.mesh_id,
            allowed_host_ids: intersection,
        })
    }

    /// Extract a [`MeshScope`] from persisted agent `labels` (`orbit.mesh_id` / `orbit.mesh_hosts`).
    pub fn from_labels(labels: &HashMap<String, String>) -> Option<Self> {
        let mesh_id = labels.get(LABEL_MESH_ID)?;
        let hosts = labels
            .get(LABEL_MESH_HOSTS)
            .map(|raw| {
                raw.split(',')
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        Self::new(mesh_id.clone(), hosts)
    }

    /// Persist this [`MeshScope`] cleanly into `labels`.
    pub fn write_labels(&self, labels: &mut HashMap<String, String>) {
        if let Some(norm) = Self::new(self.mesh_id.clone(), self.allowed_host_ids.clone()) {
            labels.insert(LABEL_MESH_ID.to_string(), norm.mesh_id);
            if norm.allowed_host_ids.is_empty() {
                labels.remove(LABEL_MESH_HOSTS);
            } else {
                labels.insert(
                    LABEL_MESH_HOSTS.to_string(),
                    norm.allowed_host_ids.join(","),
                );
            }
        }
    }
}

/// Daemon-owned unread/attention indicator for an agent session.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AttentionState {
    #[default]
    None,
    Finished,
    Error,
    Permission,
    /// Explicitly marked unread by the user (synced across all connected devices without regressing `read_seq`).
    ManualUnread,
}

/// How an incoming prompt should be delivered when the target agent already has an active turn.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActiveTurnBehavior {
    /// Steer the running turn non-destructively without cancelling running subagents or background tasks.
    ///
    /// - Runtimes with native mid-turn injection (Antigravity concurrent `session/prompt`, Codex
    ///   `turn/steer`, Claude stdin `user` frame, Pi `steer` RPC) inject human steers directly into
    ///   the active turn with zero force cancellation.
    /// - Generic ACP runtimes without native mid-turn steering degrade human `Steer` to a
    ///   non-destructive priority queue drained ahead of queued agent notifications once the active
    ///   turn settles naturally.
    /// - Agent-originated messages/notifications on ACP/Antigravity degrade `Steer` to FIFO `Queue`
    ///   so active parent turns are never disturbed.
    #[default]
    Steer,
    /// Queue strictly in FIFO order until the current turn transitions to `Idle`.
    Queue,
    /// Interrupt the current turn, await termination, then dispatch the new prompt.
    Interrupt,
}

/// Authoritative delivery lifecycle state of an agent-originated message / finish notification.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentMessageDeliveryStatus {
    /// Accepted into the recipient driver's FIFO queue behind an active turn.
    Queued,
    /// Dispatched to the underlying provider runtime (e.g. ACP `session/prompt`, Codex `turn/start`/`turn/steer`, Claude stdin frame, Pi RPC).
    Dispatched,
    /// Recipient turn processing this message or notification has settled.
    Settled,
    /// Dropped before dispatch (e.g. hard user Stop or driver exit while still queued).
    Dropped,
}

/// Isolation mode when creating a workspace.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceIsolation {
    #[default]
    Local,
    Worktree,
}

/// Strategy for creating a git worktree-backed workspace.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorktreeCreateMode {
    #[default]
    BranchOff,
    CheckoutBranch,
    CheckoutPr,
}

/// Lifecycle state of workspace `orbit.json` / `paseo.json` setup hooks.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceSetupStatus {
    #[default]
    Idle,
    Running,
    Succeeded,
    Failed,
}

/// Origin category for non-human agent timeline messages.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentMessageKind {
    DirectMessage,
    FinishNotification,
    Heartbeat,
}

/// Inline actionable permission metadata embedded in a child-to-parent permission checkpoint notification.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PermissionCheckpointRef {
    pub agent_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_id: Option<String>,
    pub request_id: String,
    pub title: String,
    pub detail: ToolCallDetail,
    pub allowed_decisions: Vec<String>,
}

/// Summary of a currently pending permission approval across managed agents.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingPermissionSummary {
    pub agent_id: String,
    pub agent_title: String,
    pub workspace_id: String,
    pub request_id: String,
    pub title: String,
    pub detail: ToolCallDetail,
    pub allowed_decisions: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub guardian_assessment: Option<crate::GuardianAssessment>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan_approval: Option<crate::PlanApprovalPayload>,
    /// True when explicit human approval is required (plan approval gate, PreToolUse fail-closed,
    /// High/Critical risk, or Guardian fail-closed/fallback verdict). Must never be delegated to
    /// Personal Router or resolved by an agent.
    #[serde(default)]
    pub human_only: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub router_recommendation: Option<crate::RouterRecommendation>,
    pub created_at: DateTime<Utc>,
}

/// Lifecycle state of a provider-owned native subagent (Claude Task, Codex collab thread, AGY subagent).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderSubagentStatus {
    Running,
    Completed,
    Failed,
    Canceled,
}

/// Read-only descriptor for a provider-native subagent surfaced in the parent's Subagents Track.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProviderSubagentDescriptor {
    pub subagent_id: String,
    pub parent_agent_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_subagent_id: Option<String>,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subtitle: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub status: ProviderSubagentStatus,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

/// The update filter stays fixed across pages. Only the chronological position advances.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct ProviderSubagentPageCursor {
    pub since_seq: u64,
    pub after_seq: u64,
}

/// Sequenced read-only timeline entry belonging to a provider-native subagent.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProviderSubagentEvent {
    pub seq: u64,
    pub parent_agent_id: String,
    pub subagent_id: String,
    pub timestamp: DateTime<Utc>,
    pub payload: TimelinePayload,
}

impl TimelinePayload {
    /// Stable identity within one provider subagent. Tags are also persisted as SQLite key prefixes.
    /// Notices can recur across steps, so they have no global identity here.
    pub fn provider_subagent_key(&self) -> Option<(&'static str, &str)> {
        let (tag, id) = match self {
            Self::AssistantThinking { item_id, .. } => ("thinking", item_id),
            Self::AssistantMessage { item_id, .. } => ("msg", item_id),
            Self::ToolCall { call_id, .. } => ("tool", call_id),
            Self::UserPrompt { message_id, .. } => ("user", message_id),
            _ => return None,
        };
        (!id.is_empty()).then_some((tag, id.as_str()))
    }
}

fn default_true() -> bool {
    true
}

fn default_idle_timeout_secs() -> u64 {
    3600
}

fn default_max_concurrent_subagents() -> u32 {
    8
}

fn default_max_subagent_depth() -> u32 {
    4
}

fn default_subagent_stall_warn_secs() -> u64 {
    300
}

fn default_subagent_stall_pause_secs() -> u64 {
    1800
}

fn default_subagent_loop_warn_threshold() -> u32 {
    5
}

fn default_resume_prompt() -> String {
    "Resume working.".to_string()
}

/// Capability pack grouping Orbit MCP orchestration tools to keep default context lightweight
/// while locking session tool definitions at launch to preserve LLM prompt cache prefixes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum McpToolPack {
    Core,
    Browser,
    Schedules,
    Workflows,
    Goals,
    Terminals,
    Artifacts,
    Lsp,
}

impl McpToolPack {
    pub const ALL: [Self; 8] = [
        Self::Core,
        Self::Browser,
        Self::Schedules,
        Self::Workflows,
        Self::Goals,
        Self::Terminals,
        Self::Artifacts,
        Self::Lsp,
    ];

    pub const fn slug(self) -> &'static str {
        match self {
            Self::Core => "core",
            Self::Browser => "browser",
            Self::Schedules => "schedules",
            Self::Workflows => "workflows",
            Self::Goals => "goals",
            Self::Terminals => "terminals",
            Self::Artifacts => "artifacts",
            Self::Lsp => "lsp",
        }
    }

    pub fn parse_slug(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "core" => Some(Self::Core),
            "browser" | "cdp" => Some(Self::Browser),
            "schedules" | "schedule" | "cron" | "heartbeats" => Some(Self::Schedules),
            "workflows" | "workflow" => Some(Self::Workflows),
            "goals" | "goal" | "monitors" | "monitor" => Some(Self::Goals),
            "terminals" | "terminal" | "pty" => Some(Self::Terminals),
            "artifacts" | "artifact" => Some(Self::Artifacts),
            "lsp" => Some(Self::Lsp),
            _ => None,
        }
    }
}

/// Per-profile MCP tool catalog policy (e.g., disallow worker profiles from spawning recursive subagents).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct McpToolPolicy {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub disabled_tools: Vec<String>,
    /// Explicit override list of capability packs to expose for this profile (overrides auto-detection).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled_packs: Option<Vec<McpToolPack>>,
    /// Capability packs explicitly suppressed even if auto-detected or enabled.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub disabled_packs: Vec<McpToolPack>,
}

impl Default for McpToolPolicy {
    fn default() -> Self {
        Self {
            enabled: true,
            disabled_tools: Vec::new(),
            enabled_packs: None,
            disabled_packs: Vec::new(),
        }
    }
}

/// Reusable host-scoped Agent Profile with specialization guidance (`when_to_use`) for orchestrators.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentProfile {
    pub profile_id: String,
    pub name: String,
    pub provider: ProviderKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub fast_mode: bool,
    pub mode: SessionMode,
    #[serde(default)]
    pub when_to_use: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_prompt_append: Option<String>,
    #[serde(default)]
    pub mcp_policy: McpToolPolicy,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

/// Host-level orchestration & lifecycle runtime settings persisted in `$ORBIT_HOME/config.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OrchestrationConfig {
    /// Inject Orbit's built-in MCP tool server into launched agents (default: `true`).
    #[serde(default = "default_true")]
    pub mcp_inject_enabled: bool,
    /// Collect idle resumable provider runtimes after `idle_timeout_secs` (default: `true`).
    #[serde(default = "default_true")]
    pub idle_cleanup_enabled: bool,
    /// Inactivity window before idle runtime collection (default: 3600s / 1 hour).
    #[serde(default = "default_idle_timeout_secs")]
    pub idle_timeout_secs: u64,
    /// Automatically reopen agents that were `Running` before a daemon restart (default: `false`).
    #[serde(default)]
    pub resume_on_startup: bool,
    /// Continuation prompt sent on startup recovery (default: `"Resume working."`).
    #[serde(default = "default_resume_prompt")]
    pub resume_prompt: String,
    /// IDs of bundled orchestration skills synced to local agent skill directories.
    #[serde(default)]
    pub installed_skills: Vec<String>,
    /// Automatically cluster closely related new conversations into existing Mission Workspaces (default: `false`; manual AI triage on demand).
    #[serde(default)]
    pub auto_cluster_enabled: bool,
    /// Prevent OS idle sleep while agents, autonomous wakeups, or scheduled runs are active (default: `true`).
    #[serde(default = "default_true")]
    pub keep_awake_while_running: bool,
    /// Account-wide default permission mode synced from clients and inherited by newly dispatched conversations/workers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_session_mode: Option<SessionMode>,
    /// Monotonic client timestamp (ms since Unix epoch) for last-write-wins sync of `default_session_mode`.
    #[serde(default)]
    pub default_session_mode_updated_at_ms: i64,
    /// Maximum concurrent active subagents executing simultaneously on this host (default: `8`, `0` = unlimited).
    #[serde(default = "default_max_concurrent_subagents")]
    pub max_concurrent_subagents: u32,
    /// Maximum nested subagent delegation depth allowed on this host (default: `4`, `0` = unlimited).
    #[serde(default = "default_max_subagent_depth")]
    pub max_subagent_depth: u32,
    /// Inactivity window (seconds without progress events while actively running) before notifying
    /// a parent agent that a subagent may be stalled (default: `300`, `0` = disabled).
    #[serde(default = "default_subagent_stall_warn_secs")]
    pub subagent_stall_warn_secs: u64,
    /// Sustained inactivity window (seconds without progress events while actively running) before
    /// interrupting a stuck subagent/workflow turn into a recoverable paused/error state
    /// (default: `1800`, `0` = disabled). Never counts time spent in `AwaitingPermission`, `Waiting`,
    /// `Initializing`, or parked inside `orbit_agent(action="wait")`.
    #[serde(default = "default_subagent_stall_pause_secs")]
    pub subagent_stall_pause_secs: u64,
    /// Consecutive identical failing tool calls within a turn before emitting a soft loop advisory
    /// to the parent agent (default: `5`, `0` = disabled).
    #[serde(default = "default_subagent_loop_warn_threshold")]
    pub subagent_loop_warn_threshold: u32,
}

impl Default for OrchestrationConfig {
    fn default() -> Self {
        Self {
            mcp_inject_enabled: true,
            idle_cleanup_enabled: true,
            idle_timeout_secs: default_idle_timeout_secs(),
            resume_on_startup: false,
            resume_prompt: default_resume_prompt(),
            installed_skills: Vec::new(),
            auto_cluster_enabled: false,
            keep_awake_while_running: true,
            default_session_mode: None,
            default_session_mode_updated_at_ms: 0,
            max_concurrent_subagents: default_max_concurrent_subagents(),
            max_subagent_depth: default_max_subagent_depth(),
            subagent_stall_warn_secs: default_subagent_stall_warn_secs(),
            subagent_stall_pause_secs: default_subagent_stall_pause_secs(),
            subagent_loop_warn_threshold: default_subagent_loop_warn_threshold(),
        }
    }
}

/// Live runtime status of the daemon's OS sleep-prevention guard (`KeepAwakeManager`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeepAwakeStatus {
    /// Whether automatic keep-awake is enabled in host configuration.
    #[serde(default)]
    pub enabled: bool,
    /// `true` while an OS sleep-prevention assertion/process is actively held.
    #[serde(default)]
    pub active: bool,
    /// Number of currently busy agents or active background runs requesting keep-awake.
    #[serde(default)]
    pub active_agents: usize,
    /// Active OS backend identifier (e.g. `"caffeinate"`, `"systemd-inhibit"`, `"windows-stub"`, `"noop"`).
    #[serde(default)]
    pub backend: String,
}

/// Status projection of a bundled Orbit orchestration skill on a host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OrchestrationSkillInfo {
    pub id: String,
    pub name: String,
    pub slash_command: String,
    pub description: String,
    pub installed: bool,
    #[serde(default)]
    pub installed_targets: Vec<String>,
    #[serde(default)]
    pub outdated: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScheduleKind {
    Schedule,
    Heartbeat,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScheduleStatus {
    Active,
    Paused,
    Completed,
}

/// Configuration for a Cron Schedule that launches a fresh agent on every trigger.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleNewAgentConfig {
    pub cwd: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    pub provider: ProviderKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub fast_mode: bool,
    pub mode: SessionMode,
    /// When `true`, `mode` was already resolved against any selected `profile_id` at creation time
    /// and must be preserved verbatim (including explicit `Ask` / `SessionMode::Default`).
    /// Pre-upgrade persisted schedules default to `false` to preserve legacy profile fallback.
    #[serde(default)]
    pub mode_exact: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile_id: Option<String>,
    #[serde(default)]
    pub worktree: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_ref: Option<String>,
    #[serde(default = "default_true")]
    pub archive_on_finish: bool,
    #[serde(default)]
    pub background: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ScheduleTarget {
    NewAgent(ScheduleNewAgentConfig),
    ExistingAgent { agent_id: String },
}

/// Persisted Cron Schedule or Heartbeat definition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleSpec {
    pub schedule_id: String,
    pub kind: ScheduleKind,
    pub name: String,
    pub cron_expr: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timezone: Option<String>,
    pub prompt: String,
    pub status: ScheduleStatus,
    pub target: ScheduleTarget,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_runs: Option<u32>,
    #[serde(default)]
    pub run_count: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_run_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_run_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_by_agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mesh_scope: Option<MeshScope>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScheduleRunStatus {
    Running,
    Succeeded,
    Failed,
    Skipped,
}

/// Execution log record for a single trigger of a Schedule or Heartbeat.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleRunRecord {
    pub run_id: String,
    pub schedule_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    pub status: ScheduleRunStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub started_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished_at: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConnectedHostStatus {
    Disabled,
    Connecting,
    Online,
    Error,
}

/// Safe projection of a Daemon-owned outbound Connected Host (for cross-host orchestration).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConnectedHostSummary {
    pub registration_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_id: Option<String>,
    pub label: String,
    pub daemon_pubkey_b64: String,
    #[serde(default)]
    pub direct_endpoints: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relay_url: Option<String>,
    pub enabled: bool,
    pub status: ConnectedHostStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    #[serde(default)]
    pub available_providers: Vec<ProviderKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hostname: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub daemon_version: Option<String>,
    pub updated_at: DateTime<Utc>,
}

/// Declarative peer member specification sent via `WireMessage::SyncMeshMembers` for
/// LWW reconciliation of a user's isolated Mesh on a Daemon.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MeshMemberSpec {
    pub host_id: String,
    pub label: String,
    pub daemon_pubkey_b64: String,
    #[serde(default)]
    pub direct_endpoints: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relay_url: Option<String>,
    pub auth_secret: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssh_alias: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_daemon_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hostname: Option<String>,
    #[serde(default)]
    pub available_providers: Vec<ProviderKind>,
    #[serde(default)]
    pub updated_at_ms: i64,
}

/// Safe projection of a revocable, least-privilege Scoped Mesh Token issued by a Daemon
/// (intentionally omits the raw secret).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MeshTokenSummary {
    pub token_id: String,
    pub mesh_id: String,
    pub peer_host_id: String,
    pub label: String,
    #[serde(default)]
    pub allowed_host_ids: Vec<String>,
    pub created_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revoked_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_used_at: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceScriptKind {
    Command,
    Service,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceScriptStatus {
    Stopped,
    Running,
    Failed,
}

/// Configured script or long-running service parsed from `orbit.json` / `paseo.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceScriptInfo {
    pub workspace_id: String,
    pub name: String,
    pub command: String,
    pub kind: WorkspaceScriptKind,
    pub status: WorkspaceScriptStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub proxy_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
}

/// Real-time setup hook progress event for worktree workspaces.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceSetupProgress {
    pub workspace_id: String,
    pub status: WorkspaceSetupStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    pub step_index: u32,
    pub total_steps: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_tail: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// Discovered nested Git repository inside a non-git parent or multi-directory project.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NestedGitRepo {
    pub path: String,
    pub relative_path: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_branch: Option<String>,
}

/// Daemon-authoritative saved project entry synced across all clients of a host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostProjectEntry {
    pub project_id: String,
    pub name: String,
    pub directories: Vec<String>,
    #[serde(default)]
    pub sort_order: i64,
    #[serde(default)]
    pub hidden: bool,
    pub updated_at_ms: i64,
}

/// Daemon-authoritative host-level UI preference snapshot synced across all connected devices.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostSyncState {
    #[serde(default)]
    pub projects: Vec<HostProjectEntry>,
    /// Per-project deletion tombstones (`project_id -> deleted_at_ms`) preventing stale clients or
    /// pre-outbox snapshots from re-seeding or resurrecting deleted sidebar projects.
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub deleted_projects: std::collections::BTreeMap<String, i64>,
    /// Ordered list of stable project keys (`project_id` or normalized `primary_cwd`) for Manual sidebar sort.
    #[serde(default)]
    pub project_order: Vec<String>,
    /// Optional preferred sidebar sort mode (`"recent"`, `"alphabetical"`, `"manual"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_sort_mode: Option<String>,
    /// Field-level LWW cross-device UI preference bag synchronized in real time across connected clients.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_ui_prefs: Option<crate::ClientUiPrefsState>,
    #[serde(default)]
    pub updated_at_ms: i64,
}

/// Auto-clustering recommendation or reversible auto-grouping metadata attached to a conversation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WorkspaceClusterSuggestion {
    pub target_workspace_id: String,
    pub target_workspace_title: String,
    pub confidence: f32,
    pub reason: String,
    #[serde(default)]
    pub auto_applied: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_workspace_id: Option<String>,
}

/// Shared Markdown Blackboard state for a Mission Workspace (`BOARD.md`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceBoardSnapshot {
    pub workspace_id: String,
    pub content: String,
    pub revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_by: Option<String>,
    pub updated_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub board_path: Option<String>,
}

/// Category of an intra-workspace collaboration or conflict-radar event.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceEventKind {
    PeerJoined,
    PeerFinished,
    BoardUpdated,
    PeerMessage,
    FileEdited,
    ConflictWarning,
    ConflictResolved,
    WorkspaceMerged,
}

/// Persisted chronological activity record inside a Mission Workspace.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceEventRecord {
    pub seq: u64,
    pub workspace_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_handle: Option<String>,
    pub kind: WorkspaceEventKind,
    pub summary: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_path: Option<String>,
    pub created_at: DateTime<Utc>,
}

/// Default idle decay window (30 minutes) for stale unresolved Conflict Radar warnings
/// once every peer in the workspace is idle (no peer foreground-running or awaiting permission).
pub const WORKSPACE_CONFLICT_IDLE_DECAY_MS: i64 = 30 * 60 * 1000;

/// Normalize a workspace-relative or absolute conflict file path for cross-platform matching:
/// strips Windows verbatim prefixes (`\\?\C:\...`, `\\?\UNC\...`), converts `\` to `/`,
/// removes leading `./` segments, and collapses redundant slashes (preserving UNC `//`).
pub fn normalize_conflict_file_path(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let stripped = if let Some(unc) = trimmed
        .strip_prefix(r"\\?\UNC\")
        .or_else(|| trimmed.strip_prefix(r"\\?\unc\"))
    {
        format!("//{unc}")
    } else if let Some(rest) = trimmed.strip_prefix(r"\\?\") {
        let bytes = rest.as_bytes();
        if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
            rest.to_string()
        } else {
            trimmed.to_string()
        }
    } else {
        trimmed.to_string()
    };

    let mut slashed = stripped.replace('\\', "/");
    while let Some(rest) = slashed.strip_prefix("./") {
        slashed = rest.to_string();
    }
    let is_unc = slashed.starts_with("//");
    let mut collapsed = String::with_capacity(slashed.len());
    let mut prev_slash = false;
    for (idx, ch) in slashed.chars().enumerate() {
        if ch == '/' {
            if (is_unc && idx < 2) || !prev_slash {
                collapsed.push('/');
            }
            prev_slash = true;
        } else {
            collapsed.push(ch);
            prev_slash = false;
        }
    }
    while collapsed.len() > 1 && collapsed.ends_with('/') {
        let bytes = collapsed.as_bytes();
        if bytes.len() == 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
            break;
        }
        collapsed.pop();
    }
    collapsed
}

/// Canonical comparison key for a normalized conflict file path.
/// Windows drive (`C:/...`) and UNC (`//server/share/...`) paths always fold ASCII case;
/// relative paths fold case when `case_insensitive` is `true` (e.g. on Windows hosts).
pub fn conflict_file_path_key(raw: &str, case_insensitive: bool) -> String {
    let norm = normalize_conflict_file_path(raw);
    let bytes = norm.as_bytes();
    let is_windows_abs = norm.starts_with("//")
        || (bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':');
    if case_insensitive || is_windows_abs {
        norm.to_ascii_lowercase()
    } else {
        norm
    }
}

/// Compute active, unresolved Conflict Radar warnings from a workspace event log.
///
/// Order-agnostic Single Source of Truth across daemon, `orbit-client-core`, sidebar,
/// and all desktop/mobile clients:
/// - Ignores warnings at or before `max(board_reset_seq, latest "Reset Shared Board" seq)`.
/// - A `ConflictResolved` with `file_path == None` (or blank) clears all earlier warnings.
/// - A `ConflictResolved` with `file_path == Some(p)` clears earlier warnings matching `p`
///   while allowing newer warnings (`seq > resolved.seq`) on `p` to re-surface.
/// - Deduplicates multiple active warnings for the same file to the latest warning per file.
/// - When `all_peers_idle` is `true` and `now_ms` is provided, warnings older than
///   `WORKSPACE_CONFLICT_IDLE_DECAY_MS` (30 minutes) naturally decay.
///
/// Returns active conflicts sorted newest-first (`seq` descending).
pub fn compute_active_workspace_conflicts(
    events: &[WorkspaceEventRecord],
    board_reset_seq: u64,
    now_ms: Option<i64>,
    all_peers_idle: bool,
) -> Vec<WorkspaceEventRecord> {
    if events.is_empty() {
        return Vec::new();
    }
    let mut effective_reset_seq = board_reset_seq;
    let mut global_resolved_seq: u64 = 0;
    let mut resolved_by_path: HashMap<String, u64> = HashMap::new();

    for ev in events {
        if ev.kind == WorkspaceEventKind::BoardUpdated
            && ev.summary.starts_with("Reset Shared Board")
            && ev.seq > effective_reset_seq
        {
            effective_reset_seq = ev.seq;
        }
    }

    for ev in events {
        if ev.seq <= effective_reset_seq || ev.kind != WorkspaceEventKind::ConflictResolved {
            continue;
        }
        let key = ev
            .file_path
            .as_deref()
            .map(|p| conflict_file_path_key(p, false))
            .filter(|k| !k.is_empty());
        match key {
            None => {
                if ev.seq > global_resolved_seq {
                    global_resolved_seq = ev.seq;
                }
            }
            Some(path_key) => {
                let entry = resolved_by_path.entry(path_key).or_insert(0);
                if ev.seq > *entry {
                    *entry = ev.seq;
                }
            }
        }
    }

    let cutoff_seq = effective_reset_seq.max(global_resolved_seq);
    let idle_cutoff_ms = if all_peers_idle {
        now_ms.map(|now| now.saturating_sub(WORKSPACE_CONFLICT_IDLE_DECAY_MS))
    } else {
        None
    };

    let mut latest_by_key: HashMap<String, WorkspaceEventRecord> = HashMap::new();
    for ev in events {
        if ev.kind != WorkspaceEventKind::ConflictWarning || ev.seq <= cutoff_seq {
            continue;
        }
        if let Some(min_ms) = idle_cutoff_ms
            && ev.created_at.timestamp_millis() < min_ms
        {
            continue;
        }
        let path_key = ev
            .file_path
            .as_deref()
            .map(|p| conflict_file_path_key(p, false))
            .filter(|k| !k.is_empty());
        if let Some(ref pk) = path_key
            && resolved_by_path.get(pk).is_some_and(|&rseq| rseq > ev.seq)
        {
            continue;
        }
        let dedup_key = path_key.unwrap_or_else(|| format!("__seq_{}", ev.seq));
        match latest_by_key.get(&dedup_key) {
            Some(existing) if existing.seq >= ev.seq => {}
            _ => {
                latest_by_key.insert(dedup_key, ev.clone());
            }
        }
    }

    let mut active: Vec<WorkspaceEventRecord> = latest_by_key.into_values().collect();
    active.sort_by_key(|a| std::cmp::Reverse(a.seq));
    active
}

/// Phase of an AI-assisted project workspace organization / triage run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceOrganizePhase {
    Running,
    Completed,
    Failed,
}

/// Live progress & outcome notification for AI workspace organization / triage.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceOrganizeEvent {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_id: Option<uuid::Uuid>,
    pub project_root: String,
    pub phase: WorkspaceOrganizePhase,
    pub message: String,
    #[serde(default)]
    pub created_workspaces: u32,
    #[serde(default)]
    pub grouped_agents: u32,
    #[serde(default)]
    pub summarized_agents: u32,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mcp_tool_policy_legacy_json_deserializes_with_defaults() {
        let legacy: McpToolPolicy =
            serde_json::from_str(r#"{"enabled":true,"disabled_tools":["kill_agent"]}"#)
                .expect("deserialize legacy");
        assert!(legacy.enabled);
        assert_eq!(legacy.disabled_tools, vec!["kill_agent"]);
        assert!(legacy.enabled_packs.is_none());
        assert!(legacy.disabled_packs.is_empty());

        for pack in McpToolPack::ALL {
            assert_eq!(McpToolPack::parse_slug(pack.slug()), Some(pack));
        }
    }

    #[test]
    fn mesh_scope_attenuation_and_labels_roundtrip() {
        let parent = MeshScope::new(
            " mesh_alice ",
            vec![
                "host_c".into(),
                "host_a".into(),
                "host_a".into(),
                " ".into(),
            ],
        )
        .expect("valid scope");
        assert_eq!(parent.mesh_id, "mesh_alice");
        assert_eq!(parent.allowed_host_ids, vec!["host_a", "host_c"]);
        assert!(parent.allows_host("host_a"));
        assert!(!parent.allows_host("host_b"));

        // Narrowing within the same mesh succeeds
        let req = MeshScope::new("mesh_alice", vec!["host_c".into(), "host_x".into()])
            .expect("valid request scope");
        let narrowed = parent.attenuate(Some(&req)).expect("narrowing allowed");
        assert_eq!(narrowed.allowed_host_ids, vec!["host_c"]);

        // Inheriting when requested is None keeps parent
        assert_eq!(parent.attenuate(None).expect("inherit scope"), parent);

        // Switching mesh_id is rejected
        let other = MeshScope::new("mesh_bob", vec!["host_a".into()]).expect("valid bob scope");
        assert!(parent.attenuate(Some(&other)).is_err());

        // Empty intersection is rejected (never widens!)
        let disjoint =
            MeshScope::new("mesh_alice", vec!["host_z".into()]).expect("valid disjoint scope");
        assert!(parent.attenuate(Some(&disjoint)).is_err());

        // Labels roundtrip
        let mut labels = HashMap::new();
        narrowed.write_labels(&mut labels);
        assert_eq!(
            labels.get(LABEL_MESH_ID).map(String::as_str),
            Some("mesh_alice")
        );
        assert_eq!(
            labels.get(LABEL_MESH_HOSTS).map(String::as_str),
            Some("host_c")
        );
        assert_eq!(MeshScope::from_labels(&labels), Some(narrowed));

        // Open-allowlist scope within a mesh removes stale LABEL_MESH_HOSTS
        let open =
            MeshScope::new("mesh_alice", std::iter::empty::<String>()).expect("valid open scope");
        open.write_labels(&mut labels);
        assert!(!labels.contains_key(LABEL_MESH_HOSTS));
        assert_eq!(MeshScope::from_labels(&labels), Some(open));
    }

    #[test]
    fn conflict_radar_resolution_windows_paths_and_idle_decay() {
        assert_eq!(
            normalize_conflict_file_path(r"\\?\C:\Repo\src\lib.rs"),
            "C:/Repo/src/lib.rs"
        );
        assert_eq!(
            normalize_conflict_file_path(r"\\?\UNC\server\share\repo\"),
            "//server/share/repo"
        );
        assert_eq!(
            normalize_conflict_file_path(r".\src\main.rs"),
            "src/main.rs"
        );
        assert_eq!(
            conflict_file_path_key(r"\\?\C:\Repo\SRC\Main.rs", false),
            "c:/repo/src/main.rs"
        );

        let kind_json =
            serde_json::to_string(&WorkspaceEventKind::ConflictResolved).expect("serialize kind");
        assert_eq!(kind_json, r#""conflict_resolved""#);
        let roundtrip: WorkspaceEventKind =
            serde_json::from_str(&kind_json).expect("deserialize kind");
        assert_eq!(roundtrip, WorkspaceEventKind::ConflictResolved);

        let now = Utc::now();
        let old = now - chrono::Duration::minutes(45);
        let mk = |seq: u64,
                  kind: WorkspaceEventKind,
                  summary: &str,
                  file_path: Option<&str>,
                  created_at: DateTime<Utc>| WorkspaceEventRecord {
            seq,
            workspace_id: "ws_1".into(),
            agent_id: Some("ag_1".into()),
            agent_handle: Some("peer".into()),
            kind,
            summary: summary.into(),
            file_path: file_path.map(str::to_string),
            created_at,
        };

        // Per-file resolution clears matching warning across Windows/POSIX variants while keeping other files active.
        let events = vec![
            mk(
                1,
                WorkspaceEventKind::ConflictWarning,
                "Conflict A",
                Some(r"src\a.rs"),
                now,
            ),
            mk(
                2,
                WorkspaceEventKind::ConflictWarning,
                "Conflict B",
                Some("src/b.rs"),
                now,
            ),
            mk(
                3,
                WorkspaceEventKind::ConflictResolved,
                "Resolved A",
                Some("./src/a.rs"),
                now,
            ),
        ];
        let active =
            compute_active_workspace_conflicts(&events, 0, Some(now.timestamp_millis()), false);
        assert_eq!(active.iter().map(|e| e.seq).collect::<Vec<_>>(), vec![2]);

        // Re-warning on the resolved file surfaces again (newest-first).
        let mut rewarn = events.clone();
        rewarn.push(mk(
            4,
            WorkspaceEventKind::ConflictWarning,
            "Conflict A2",
            Some("src/a.rs"),
            now,
        ));
        let active2 =
            compute_active_workspace_conflicts(&rewarn, 0, Some(now.timestamp_millis()), false);
        assert_eq!(
            active2.iter().map(|e| e.seq).collect::<Vec<_>>(),
            vec![4, 2]
        );

        // Order-agnostic global resolution clears all earlier warnings.
        let global = vec![
            mk(
                5,
                WorkspaceEventKind::ConflictResolved,
                "Cleared all",
                None,
                now,
            ),
            mk(
                2,
                WorkspaceEventKind::ConflictWarning,
                "Conflict B",
                Some("src/b.rs"),
                now,
            ),
        ];
        assert!(
            compute_active_workspace_conflicts(&global, 0, Some(now.timestamp_millis()), false)
                .is_empty()
        );

        // Idle decay (> 30 min) clears stale warnings only when all peers are idle.
        let stale = vec![mk(
            1,
            WorkspaceEventKind::ConflictWarning,
            "Old",
            Some("src/old.rs"),
            old,
        )];
        assert_eq!(
            compute_active_workspace_conflicts(&stale, 0, Some(now.timestamp_millis()), false)
                .len(),
            1
        );
        assert!(
            compute_active_workspace_conflicts(&stale, 0, Some(now.timestamp_millis()), true)
                .is_empty()
        );
    }
}
