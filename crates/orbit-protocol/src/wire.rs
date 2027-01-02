//! Client-to-Daemon and Daemon-to-Client RPC wire envelope (`WireMessage`),
//! binary PTY framing (`TerminalBinaryFrame`), and Zstd/E2EE frame codecs.

use std::collections::{BTreeMap, HashMap};

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::*;

fn wire_default_true() -> bool {
    true
}

fn wire_default_symbol_limit() -> u32 {
    30
}

fn wire_default_lsp_limit() -> u32 {
    50
}

fn wire_default_usage_days() -> u32 {
    7
}

fn wire_default_workflow_concurrency() -> u32 {
    3
}

fn wire_is_zero_u64(v: &u64) -> bool {
    *v == 0
}

fn wire_default_media_preview_quality() -> u8 {
    82
}

/// Requested server-side media optimization variant for [`WireMessage::ReadMediaPreview`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(tag = "variant", rename_all = "snake_case")]
pub enum MediaPreviewKind {
    /// Downscaled web-ready image preview (progressive/baseline JPEG for opaque images,
    /// resized PNG for alpha images, pass-through for small/SVG/animated media).
    ImageThumbnail {
        /// Maximum pixel length of the longer edge (clamped server-side to `128..=2560`).
        max_edge: u32,
        /// Encoder quality hint (`50..=92`, default `82`).
        #[serde(default = "wire_default_media_preview_quality")]
        quality: u8,
    },
    /// Fast first-frame JPEG poster extracted from a video file.
    VideoPoster {
        /// Maximum pixel length of the longer edge (clamped server-side to `128..=1600`).
        max_edge: u32,
    },
    /// Fast-start / smooth-bitrate preview MP4 stream for low-latency remote playback.
    VideoFastStream,
}

/// Boxed wire payload for [`WireMessage::ReadMediaPreview`] (keeps `size_of::<WireMessage>()` compact).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReadMediaPreviewRequest {
    pub request_id: Uuid,
    pub cwd: String,
    pub path: String,
    pub kind: MediaPreviewKind,
    #[serde(default)]
    pub offset_bytes: u64,
    #[serde(default)]
    pub max_bytes: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_etag: Option<String>,
    #[serde(default, skip_serializing_if = "wire_is_zero_u64")]
    pub stream_id: u64,
}

fn deserialize_uuid_or_null<'de, D>(deserializer: D) -> Result<Uuid, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Ok(Option::<Uuid>::deserialize(deserializer)?.unwrap_or_else(Uuid::nil))
}

/// Boxed wire payload for [`WireMessage::UpsertProjectMemory`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpsertProjectMemoryRequest {
    pub request_id: Uuid,
    pub cwd: String,
    pub id: Option<String>,
    pub title: String,
    pub content: String,
    pub category: MemoryCategory,
    pub status: Option<MemoryStatus>,
    #[serde(default)]
    pub file_paths: Vec<String>,
    #[serde(default)]
    pub tags: Vec<String>,
}

/// Boxed wire payload for [`WireMessage::CreateWorkspace`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateWorkspaceRequest {
    pub request_id: Uuid,
    pub source_cwd: String,
    pub title: Option<String>,
    /// If `Some(branch_name)`, creates an isolated git worktree under `$ORBIT_HOME/worktrees/`.
    pub worktree_branch: Option<String>,
    pub base_ref: Option<String>,
    #[serde(default)]
    pub isolation: WorkspaceIsolation,
    #[serde(default)]
    pub worktree_mode: WorktreeCreateMode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pr_number: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_workspace_id: Option<String>,
    #[serde(default)]
    pub background: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idempotency_key: Option<String>,
    /// Explicit curated flag (`Some(true)` for user-created Mission Workspaces).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub is_curated: Option<bool>,
    /// Optional one-line mission goal for a curated Mission Workspace.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mission_goal: Option<String>,
    /// Optional logical project root (defaults to `source_cwd`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_root: Option<String>,
}

/// Boxed wire payload for [`WireMessage::WorkspaceFileContentResponse`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkspaceFileContentResponsePayload {
    pub request_id: Uuid,
    pub cwd: String,
    pub path: String,
    pub resolved_path: String,
    /// `"text"` | `"image"` | `"pdf"` | `"audio"` | `"video"` | `"binary"`
    pub content_kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
    pub content: String,
    pub size_bytes: u64,
    pub truncated: bool,
    /// SHA-256 hex digest of exact disk bytes for optimistic concurrency.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub etag: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mtime_unix_ms: Option<i64>,
    #[serde(default)]
    pub writable: bool,
    /// `"lf"` | `"crlf"` | `"mixed"`
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line_ending: Option<String>,
    /// Starting byte offset of `content` within the source file (`0` for initial/full reads).
    #[serde(default)]
    pub offset_bytes: u64,
    /// Next byte offset to request for chunked continuation (`offset_bytes + chunk_raw_bytes`).
    #[serde(default)]
    pub next_offset_bytes: u64,
    /// `true` when `expected_etag` did not match the live disk file during a chunked read.
    #[serde(default)]
    pub etag_mismatch: bool,
}

/// Boxed wire payload for [`WireMessage::CreateAgent`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateAgentRequest {
    pub request_id: Uuid,
    pub cwd: String,
    #[serde(default)]
    pub extra_dirs: Vec<String>,
    pub title: Option<String>,
    pub provider: ProviderKind,
    pub model: Option<String>,
    #[serde(default)]
    pub effort: Option<ReasoningEffort>,
    pub mode: SessionMode,
    pub initial_prompt: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initial_display_prompt: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub initial_badges: Vec<PromptBadge>,
    #[serde(default)]
    pub worktree: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_host_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile_id: Option<String>,
    #[serde(default)]
    pub background: bool,
    #[serde(default)]
    pub auto_archive: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_on_finish: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idempotency_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_ref: Option<String>,
    #[serde(default)]
    pub worktree_mode: WorktreeCreateMode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// Optional short collaborative handle within the workspace (e.g. `lead`, `reviewer`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handle: Option<String>,
    /// Override automatic clustering into an existing Mission Workspace (defaults to host config).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_cluster: Option<bool>,
    /// Enable Fast output mode (lower latency, higher quota usage) when supported by the model.
    /// `None` inherits the profile default; `Some(false)` explicitly disables fast mode.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode: Option<bool>,
    /// Optional ACP registry agent ID when `provider == ProviderKind::Acp`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    /// Optional initial labels persisted atomically before the worker driver launches
    /// (e.g. `orbit.routed_by_agent` and `orbit.routed_by_host` for remote router dispatch).
    #[serde(default, skip_serializing_if = "HashMap::is_empty")]
    pub labels: HashMap<String, String>,
    /// Optional isolated Mesh execution scope (`mesh_id` + host allowlist).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mesh_scope: Option<MeshScope>,
    /// Optional wall-clock execution limit (seconds) for managed subagents before timeout `Error`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_duration_secs: Option<u64>,
    /// Optional structured slash command / skill / review invocation expanded server-side.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command_invocation: Option<crate::SlashCommandInvocation>,
}

/// Boxed wire payload for [`WireMessage::ForkAgent`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ForkAgentRequest {
    pub request_id: Uuid,
    pub source_agent_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub up_to_seq: Option<u64>,
    #[serde(default)]
    pub target: ForkTarget,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initial_prompt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_host_id: Option<String>,
}

/// Boxed wire payload for [`WireMessage::SendPrompt`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SendPromptRequest {
    pub request_id: Uuid,
    pub agent_id: String,
    pub prompt: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_prompt: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub badges: Vec<PromptBadge>,
    #[serde(default)]
    pub active_turn_behavior: ActiveTurnBehavior,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub caller_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub caller_host_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub caller_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_on_finish: Option<bool>,
    /// Optional structured slash command / skill / review invocation expanded server-side.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command_invocation: Option<crate::SlashCommandInvocation>,
}

/// Returns `true` when `badges` contains a slash workflow directive (`/plan` or `/grill-me`)
/// that must execute inside read-only [`SessionMode::Plan`] starting at the turn boundary.
pub fn badges_require_plan_mode(badges: &[PromptBadge]) -> bool {
    badges.iter().any(|b| {
        b.kind == "slash"
            && (b.label.eq_ignore_ascii_case("/plan") || b.label.eq_ignore_ascii_case("/grill-me"))
    })
}

/// Boxed wire payload for [`WireMessage::UpdateAgent`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpdateAgentRequest {
    pub request_id: Uuid,
    pub agent_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<ReasoningEffort>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<SessionMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub labels: Option<HashMap<String, String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handle: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode: Option<bool>,
}

/// Boxed wire payload for [`WireMessage::CreateSchedule`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateScheduleRequest {
    pub request_id: Uuid,
    pub name: String,
    pub cron_expr: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timezone: Option<String>,
    pub prompt: String,
    pub target: ScheduleTarget,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_runs: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_by_agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mesh_scope: Option<MeshScope>,
}

/// Boxed wire payload for [`WireMessage::UpdateSchedule`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpdateScheduleRequest {
    pub request_id: Uuid,
    pub schedule_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cron_expr: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timezone: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_runs: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archive_on_finish: Option<bool>,
}

/// Boxed wire payload for [`WireMessage::UpsertManagedSkill`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpsertManagedSkillRequest {
    pub request_id: Uuid,
    pub scope: SkillWriteScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    pub slug: String,
    pub name: String,
    pub description: String,
    pub content: String,
    pub enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_etag: Option<String>,
    /// Create-only intent: refuse to overwrite an existing skill at this slug. Defaults to
    /// `false` so older peers that omit the field keep the previous upsert semantics.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub create_only: bool,
}

/// Boxed wire payload for [`WireMessage::AskSideQuestion`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AskSideQuestionRequest {
    pub request_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    pub cwd: String,
    pub provider: ProviderKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<ReasoningEffort>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode: Option<bool>,
    pub question: String,
    #[serde(default)]
    pub context_summary: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachments: Vec<SideQuestionAttachment>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub quotes: Vec<SideQuestionQuote>,
    #[serde(default, skip_serializing_if = "wire_is_false")]
    pub force_fresh_fork: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub entry_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_key: Option<String>,
    #[serde(default, skip_serializing_if = "wire_is_false")]
    pub rich_events: bool,
}

/// Boxed wire payload for [`WireMessage::UpsertArtifact`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpsertArtifactRequest {
    pub request_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub artifact_id: Option<String>,
    pub workspace_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    pub title: String,
    pub kind: ArtifactKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resource_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mcp_server_name: Option<String>,
    pub content: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary_note: Option<String>,
}

/// Boxed wire payload for [`WireMessage::UpsertPathRule`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpsertPathRuleRequest {
    pub request_id: Uuid,
    pub cwd: String,
    pub scope: RuleScope,
    pub name: String,
    #[serde(default)]
    pub description: String,
    pub trigger_mode: RuleTriggerMode,
    #[serde(default)]
    pub globs: Vec<String>,
    #[serde(default = "wire_default_true")]
    pub enabled: bool,
    pub body: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_etag: Option<String>,
}

/// Boxed wire payload for [`WireMessage::UpsertEventTrigger`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpsertEventTriggerRequest {
    pub request_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trigger_id: Option<String>,
    pub name: String,
    pub source: TriggerSourceKind,
    #[serde(default)]
    pub event_filters: Vec<String>,
    pub prompt_template: String,
    pub target: TriggerDispatchTarget,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret: Option<String>,
    #[serde(default)]
    pub keep_existing_secret: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub github_poll: Option<GitHubPollConfig>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub github_token: Option<String>,
    #[serde(default)]
    pub keep_existing_token: bool,
    pub enabled: bool,
}

/// Boxed wire payload for [`WireMessage::StartBatchFanout`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StartBatchFanoutRequest {
    pub request_id: Uuid,
    pub name: String,
    pub cwd: String,
    pub csv_content: String,
    pub prompt_template: String,
    pub provider: ProviderKind,
    #[serde(default)]
    pub model: Option<String>,
    pub mode: SessionMode,
    #[serde(default = "wire_default_workflow_concurrency")]
    pub max_concurrency: u32,
    #[serde(default)]
    pub isolated_worktree: bool,
}

/// Boxed wire payload for [`WireMessage::StartBestOfN`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StartBestOfNRequest {
    pub request_id: Uuid,
    pub name: String,
    pub cwd: String,
    pub prompt: String,
    pub candidates: Vec<BestOfNCandidateSpec>,
    pub mode: SessionMode,
    #[serde(default)]
    pub verify_command: Option<String>,
}

/// Boxed wire payload for [`WireMessage::UpsertImChannel`] (identical flattened JSON representation).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpsertImChannelRequest {
    pub request_id: Uuid,
    #[serde(default)]
    pub channel_id: Option<String>,
    pub name: String,
    pub platform: ImPlatform,
    pub enabled: bool,
    #[serde(default)]
    pub transport_mode: ImTransportMode,
    #[serde(default)]
    pub app_id: Option<String>,
    #[serde(default)]
    pub primary_secret: Option<String>,
    #[serde(default)]
    pub signing_secret: Option<String>,
    #[serde(default)]
    pub app_token: Option<String>,
    #[serde(default)]
    pub public_key: Option<String>,
    #[serde(default = "wire_default_true")]
    pub keep_existing_secrets: bool,
    #[serde(default)]
    pub allowed_chat_ids: Vec<String>,
    #[serde(default)]
    pub allowed_user_ids: Vec<String>,
    pub default_workspace_cwd: String,
    pub default_provider: ProviderKind,
    pub default_mode: SessionMode,
    #[serde(default = "wire_default_true")]
    pub forward_approvals: bool,
    #[serde(default)]
    pub routing_mode: ImRoutingMode,
    #[serde(default)]
    pub router_mirror_policy: RouterImMirrorPolicy,
}

/// Client-to-Daemon and Daemon-to-Client RPC envelope over WebSocket / E2EE Relay.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum WireMessage {
    Hello {
        client_id: String,
        client_name: String,
        protocol_version: u32,
        #[serde(default = "wire_default_true")]
        supports_zstd: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mesh_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mesh_hosts: Option<Vec<String>>,
    },
    Welcome {
        host: Box<HostInfo>,
    },
    Ping {
        ts_ms: u64,
    },
    Pong {
        ts_ms: u64,
    },

    ListProjectMemories {
        request_id: Uuid,
        cwd: String,
        status: Option<MemoryStatus>,
        category: Option<MemoryCategory>,
        query: Option<String>,
        limit: Option<u32>,
    },
    ProjectMemoriesList {
        request_id: Uuid,
        cwd: String,
        items: Vec<ProjectMemoryItem>,
    },
    UpsertProjectMemory(Box<UpsertProjectMemoryRequest>),
    ProjectMemorySaved {
        request_id: Uuid,
        item: Box<ProjectMemoryItem>,
    },
    ConfirmProjectMemory {
        request_id: Uuid,
        cwd: String,
        id: String,
    },
    DeleteProjectMemory {
        request_id: Uuid,
        cwd: String,
        id: String,
    },
    ProjectMemoryDeleted {
        request_id: Uuid,
        id: String,
        deleted: bool,
    },
    RecallProjectMemories {
        request_id: Uuid,
        cwd: String,
        query: String,
        limit: Option<u32>,
        include_unconfirmed: Option<bool>,
    },
    ProjectMemoryRecallResult {
        request_id: Uuid,
        cwd: String,
        hits: Vec<ProjectMemorySearchHit>,
    },
    GetVoiceConfig {
        request_id: Uuid,
    },
    UpdateVoiceConfig {
        request_id: Uuid,
        config: Box<VoiceConfig>,
    },
    VoiceConfigState {
        request_id: Uuid,
        #[serde(flatten)]
        state: Box<VoiceConfigState>,
    },
    DownloadVoiceModel {
        request_id: Uuid,
        model_id: String,
    },
    DeleteVoiceModel {
        request_id: Uuid,
        model_id: String,
    },
    TranscribeVoiceAudio {
        request_id: Uuid,
        pcm16_le_base64: String,
        sample_rate_hz: u32,
        language: Option<String>,
        agent_id: Option<String>,
    },
    /// Route a transcript produced by the client STT fallback through the same host policy.
    ParseVoiceTranscript {
        request_id: Uuid,
        text: String,
        language: Option<String>,
        agent_id: Option<String>,
    },
    VoiceTranscriptionResult {
        request_id: Uuid,
        #[serde(flatten)]
        result: VoiceTranscriptionResult,
    },
    ApproveVoicePermission {
        request_id: Uuid,
        agent_id: String,
        permission_request_id: String,
        confirmed: bool,
    },
    VoicePermissionResult {
        request_id: Uuid,
        safety: VoiceApprovalSafety,
    },
    SynthesizeVoiceSpeech {
        request_id: Uuid,
        text: String,
        language: Option<String>,
        voice_id: Option<String>,
    },
    VoiceSpeechResult {
        request_id: Uuid,
        #[serde(flatten)]
        result: VoiceSpeechResult,
    },

    // Workspaces, Directory Browser & Git / Worktrees
    DiscoverProjects {
        request_id: Uuid,
    },
    DiscoveredProjectsSnapshot {
        request_id: Uuid,
        projects: Vec<DiscoveredProject>,
    },
    ListDirectory {
        request_id: Uuid,
        path: Option<String>,
    },
    DirectoryEntriesResponse {
        request_id: Uuid,
        current_path: String,
        parent_path: Option<String>,
        entries: Vec<DirectoryEntry>,
    },
    ListModels {
        request_id: Uuid,
    },
    ModelsSnapshot {
        request_id: Uuid,
        models: HashMap<ProviderKind, Vec<ModelOption>>,
    },
    ListWorkspaces {
        request_id: Uuid,
        #[serde(default)]
        include_archived: bool,
        #[serde(default)]
        include_background: bool,
    },
    WorkspacesSnapshot {
        request_id: Uuid,
        workspaces: Vec<WorkspaceSummary>,
    },
    CreateWorkspace(Box<CreateWorkspaceRequest>),
    WorkspaceCreated {
        request_id: Uuid,
        workspace: Box<WorkspaceSummary>,
    },
    WorkspaceUpdated {
        workspace: Box<WorkspaceSummary>,
    },
    /// Coalesced OS-native filesystem invalidation pushed when files, Git state, or skills/rules
    /// change inside an active workspace root.
    WorkspaceFilesChanged {
        workspace_id: String,
        cwd: String,
        #[serde(default)]
        changed_paths: Vec<String>,
        #[serde(default)]
        git_changed: bool,
        #[serde(default)]
        skills_or_rules_changed: bool,
    },
    WorkspaceSetupProgress {
        progress: WorkspaceSetupProgress,
    },
    RenameWorkspace {
        request_id: Uuid,
        workspace_id: String,
        title: String,
    },
    ArchiveWorkspace {
        request_id: Uuid,
        workspace_id: String,
        /// When `true`, disbands the workspace and moves its active conversations back to unfiled inbox instead of archiving them.
        #[serde(default)]
        keep_agents_unclassified: bool,
    },
    UnarchiveWorkspace {
        request_id: Uuid,
        workspace_id: String,
    },
    ListWorkspaceScripts {
        request_id: Uuid,
        workspace_id: String,
    },
    WorkspaceScriptsSnapshot {
        request_id: Uuid,
        workspace_id: String,
        scripts: Vec<WorkspaceScriptInfo>,
    },
    StartWorkspaceScript {
        request_id: Uuid,
        workspace_id: String,
        script_name: String,
    },
    StopWorkspaceScript {
        request_id: Uuid,
        workspace_id: String,
        script_name: String,
    },
    WorkspaceScriptUpdated {
        script: WorkspaceScriptInfo,
    },
    GetGitStatus {
        request_id: Uuid,
        cwd: String,
    },
    GitStatusResponse {
        request_id: Uuid,
        status: Box<GitStatusSnapshot>,
    },
    /// Inspect whether `cwd` is a Git repository and discover nested Git repos inside it / `extra_dirs`.
    InspectGitRepos {
        request_id: Uuid,
        cwd: String,
        #[serde(default)]
        extra_dirs: Vec<String>,
    },
    GitReposResponse {
        request_id: Uuid,
        cwd: String,
        is_git_repo: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        git_branch: Option<String>,
        #[serde(default)]
        repos: Vec<NestedGitRepo>,
    },
    GetGitDiff {
        request_id: Uuid,
        cwd: String,
        path: Option<String>,
        staged: bool,
    },
    GitDiffResponse {
        request_id: Uuid,
        cwd: String,
        path: Option<String>,
        unified_diff: String,
        /// Canonicalized host-side Git working-tree root (resolving directory symlinks).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        repo_root: Option<String>,
        /// Repository-root-relative subdirectory prefix for `cwd` (`""` at repo root, `"pkg"` in `<repo>/pkg`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        repo_prefix: Option<String>,
    },
    GitStageFiles {
        request_id: Uuid,
        cwd: String,
        #[serde(default)]
        paths: Vec<String>,
        #[serde(default)]
        all: bool,
    },
    GitUnstageFiles {
        request_id: Uuid,
        cwd: String,
        #[serde(default)]
        paths: Vec<String>,
        #[serde(default)]
        all: bool,
    },
    GitApplyHunk {
        request_id: Uuid,
        cwd: String,
        patch: String,
        #[serde(default)]
        reverse: bool,
        #[serde(default)]
        cached: bool,
    },
    GitDiscardFiles {
        request_id: Uuid,
        cwd: String,
        paths: Vec<String>,
        #[serde(default)]
        include_untracked: bool,
    },
    GitCommit {
        request_id: Uuid,
        cwd: String,
        message: String,
        #[serde(default)]
        amend: bool,
    },
    GitPush {
        request_id: Uuid,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        remote: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        branch: Option<String>,
        #[serde(default)]
        set_upstream: bool,
    },
    GitCreatePr {
        request_id: Uuid,
        cwd: String,
        title: String,
        #[serde(default)]
        body: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        base: Option<String>,
        #[serde(default)]
        draft: bool,
    },
    GitMutationResult {
        request_id: Uuid,
        cwd: String,
        result: Box<GitMutationOutcome>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        status: Option<Box<GitStatusSnapshot>>,
    },
    GitStashList {
        request_id: Uuid,
        cwd: String,
    },
    GitStashPush {
        request_id: Uuid,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        message: Option<String>,
        #[serde(default)]
        include_untracked: bool,
    },
    GitStashApply {
        request_id: Uuid,
        cwd: String,
        stash_ref: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_oid: Option<String>,
    },
    GitStashPop {
        request_id: Uuid,
        cwd: String,
        stash_ref: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_oid: Option<String>,
    },
    GitStashDrop {
        request_id: Uuid,
        cwd: String,
        stash_ref: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_oid: Option<String>,
    },
    GitRebaseStatus {
        request_id: Uuid,
        cwd: String,
    },
    GitRebaseStart {
        request_id: Uuid,
        cwd: String,
        onto_ref: String,
    },
    GitRebaseContinue {
        request_id: Uuid,
        cwd: String,
    },
    GitRebaseAbort {
        request_id: Uuid,
        cwd: String,
    },
    GitRebaseSkip {
        request_id: Uuid,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_step: Option<u32>,
    },
    GitListConflicts {
        request_id: Uuid,
        cwd: String,
    },
    GitResolveConflict {
        request_id: Uuid,
        cwd: String,
        path: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        block_index: Option<u32>,
        resolution: GitConflictResolution,
        #[serde(default = "wire_default_true")]
        auto_stage: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_sha256: Option<String>,
    },
    GitPrStatus {
        request_id: Uuid,
        cwd: String,
    },
    GitGenerateCommitMessage {
        request_id: Uuid,
        cwd: String,
    },
    GitListBranches {
        request_id: Uuid,
        cwd: String,
    },
    GitCheckoutBranch {
        request_id: Uuid,
        cwd: String,
        branch: String,
        #[serde(default)]
        create: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        start_point: Option<String>,
    },
    GitBranchCheckedOut {
        request_id: Uuid,
        cwd: String,
        result: Box<GitCheckoutBranchResult>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        status: Option<Box<GitStatusSnapshot>>,
    },
    GitCollabResponse {
        request_id: Uuid,
        cwd: String,
        payload: Box<GitCollabQueryResult>,
    },
    ListWorkspaceFiles {
        request_id: Uuid,
        cwd: String,
    },
    WorkspaceFilesResponse {
        request_id: Uuid,
        cwd: String,
        files: Vec<String>,
    },
    SearchWorkspaceSymbols {
        request_id: Uuid,
        cwd: String,
        query: String,
        #[serde(default = "wire_default_symbol_limit")]
        limit: u32,
    },
    WorkspaceSymbolsResponse {
        request_id: Uuid,
        cwd: String,
        symbols: Vec<WorkspaceSymbolEntry>,
        #[serde(default)]
        truncated: bool,
    },
    /// Query the daemon's authoritative full-history SQLite FTS5 index (`timeline_events_fts`).
    /// When `agent_id` is `Some`, returns individual matching events within that session
    /// (for in-session `Cmd+F` across unloaded historical turns); when `None`, returns the
    /// highest-ranked match per conversation across all sessions on this host.
    SearchMessages {
        request_id: Uuid,
        query: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        limit: Option<u32>,
    },
    SearchMessagesResult {
        request_id: Uuid,
        hits: Vec<RemoteMessageSearchHit>,
    },
    ReadWorkspaceFile {
        request_id: Uuid,
        cwd: String,
        path: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max_bytes: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        offset_bytes: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_etag: Option<String>,
    },
    /// Zero-Base64 binary Range fetch for viewer-safe media (images, video, audio, PDF).
    /// Daemon responds with a binary [`MediaBinaryFrame`] (`DIRECT_BIN_MEDIA` / `E2EE_FRAME_MEDIA`)
    /// or a correlated [`WireMessage::RpcError`].
    ReadMediaRange {
        request_id: Uuid,
        cwd: String,
        path: String,
        #[serde(default)]
        offset_bytes: u64,
        #[serde(default)]
        max_bytes: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_etag: Option<String>,
        #[serde(default, skip_serializing_if = "wire_is_zero_u64")]
        stream_id: u64,
    },
    /// Server-side optimized media preview/poster/fast-start stream fetch.
    /// Daemon responds with a binary [`MediaBinaryFrame`] (`DIRECT_BIN_MEDIA` / `E2EE_FRAME_MEDIA`)
    /// or a correlated [`WireMessage::RpcError`].
    ReadMediaPreview(Box<ReadMediaPreviewRequest>),
    /// Best-effort cancellation of queued or in-flight media chunks for `stream_id`
    /// (for example when a `<video>` player seeks away or a viewer closes).
    CancelMediaStream {
        stream_id: u64,
    },
    WorkspaceFileContentResponse(Box<WorkspaceFileContentResponsePayload>),
    WriteWorkspaceFile {
        request_id: Uuid,
        cwd: String,
        path: String,
        content: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_etag: Option<String>,
        #[serde(default)]
        force: bool,
    },
    WorkspaceFileWritten {
        request_id: Uuid,
        cwd: String,
        path: String,
        etag: String,
        size_bytes: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mtime_unix_ms: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        conflict: Option<Box<WorkspaceFileConflict>>,
    },
    CreateWorkspaceEntry {
        request_id: Uuid,
        cwd: String,
        path: String,
        #[serde(default)]
        is_dir: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        initial_content: Option<String>,
    },
    RenameWorkspaceEntry {
        request_id: Uuid,
        cwd: String,
        old_path: String,
        new_path: String,
    },
    DeleteWorkspaceEntry {
        request_id: Uuid,
        cwd: String,
        path: String,
    },
    WorkspaceEntryMutated {
        request_id: Uuid,
        cwd: String,
        path: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        new_path: Option<String>,
        /// `"created_file"` | `"created_dir"` | `"renamed"` | `"deleted"`
        action: String,
    },

    // Agents & Interactive Orchestration
    ListAgents {
        request_id: Uuid,
        workspace_id: Option<String>,
        #[serde(default)]
        include_archived: bool,
        #[serde(default)]
        include_background: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_agent_id: Option<String>,
    },
    AgentsSnapshot {
        request_id: Uuid,
        agents: Vec<AgentSummary>,
    },
    CreateAgent(Box<CreateAgentRequest>),
    AgentCreated {
        request_id: Uuid,
        agent: Box<AgentSummary>,
    },
    /// Fork/branch an existing conversation into a new session (same directory or fresh git worktree).
    ForkAgent(Box<ForkAgentRequest>),
    AgentForked {
        request_id: Uuid,
        agent: Box<AgentSummary>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        workspace: Option<Box<WorkspaceSummary>>,
    },
    AgentUpdated {
        agent: Box<AgentSummary>,
    },
    AgentDeleted {
        agent_id: String,
    },
    SendPrompt(Box<SendPromptRequest>),
    EnqueuePrompt {
        request_id: Uuid,
        agent_id: String,
        prompt: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        display_prompt: Option<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        badges: Vec<PromptBadge>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queue_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        command_invocation: Option<Box<SlashCommandInvocation>>,
    },
    RemoveQueuedPrompt {
        request_id: Uuid,
        agent_id: String,
        queue_id: String,
    },
    FlushQueuedPromptNow {
        request_id: Uuid,
        agent_id: String,
        queue_id: String,
        #[serde(default, skip_serializing_if = "wire_is_false")]
        steer_only_if_no_pending_gates: bool,
    },
    ReorderQueuedPrompts {
        request_id: Uuid,
        agent_id: String,
        queue_ids: Vec<String>,
    },
    UpgradeDaemon {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        target_version: Option<String>,
    },
    InterruptTurn {
        request_id: Uuid,
        agent_id: String,
        #[serde(default, skip_serializing_if = "wire_is_false")]
        preserve_queue: bool,
    },
    RestartAgentRuntime {
        request_id: Uuid,
        agent_id: String,
    },
    SetSessionMode {
        request_id: Uuid,
        agent_id: String,
        mode: SessionMode,
    },
    SetAgentConfig {
        request_id: Uuid,
        agent_id: String,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        /// Optional atomic fast-mode toggle applied alongside model/effort in a single RPC
        /// (eliminates concurrent `SetAgentConfig` + `UpdateAgent` race conditions).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        fast_mode: Option<bool>,
    },
    SetAgentModel {
        request_id: Uuid,
        agent_id: String,
        model: Option<String>,
    },
    SwitchAgentProvider {
        request_id: Uuid,
        agent_id: String,
        provider: ProviderKind,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        effort: Option<ReasoningEffort>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        acp_agent_id: Option<String>,
    },
    ArchiveAgent {
        request_id: Uuid,
        agent_id: String,
    },
    UnarchiveAgent {
        request_id: Uuid,
        agent_id: String,
    },
    KillAgent {
        request_id: Uuid,
        agent_id: String,
    },
    DeleteAgent {
        request_id: Uuid,
        agent_id: String,
    },
    DetachAgent {
        request_id: Uuid,
        agent_id: String,
    },
    MarkAgentRead {
        request_id: Uuid,
        agent_id: String,
        /// Optional explicit highest seq read by the client; defaults to daemon's current `latest_seq`.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        seen_seq: Option<u64>,
    },
    MarkAgentUnread {
        request_id: Uuid,
        agent_id: String,
    },
    SetAgentPinned {
        request_id: Uuid,
        agent_id: String,
        pinned: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pinned_order: Option<i64>,
    },
    UpdateAgent(Box<UpdateAgentRequest>),
    ListPendingPermissions {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent_id: Option<String>,
    },
    PendingPermissionsSnapshot {
        request_id: Uuid,
        permissions: Vec<PendingPermissionSummary>,
    },
    /// Preview the exact file-level changes and external conflicts before rewinding an agent.
    PreviewRewindAgent {
        request_id: Uuid,
        agent_id: String,
        #[serde(alias = "to_before_seq")]
        to_seq: u64,
    },
    /// File-level dry-run preview returned for `PreviewRewindAgent`.
    RewindPreviewResult {
        request_id: Uuid,
        agent_id: String,
        to_seq: u64,
        checkpoint_kind: RewindCheckpointKind,
        #[serde(default)]
        files: Vec<RewindPreviewFile>,
        #[serde(default)]
        external_conflicts: Vec<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        safety_warnings: Option<Box<RewindSafetyWarnings>>,
    },
    /// Rewind an agent session to strictly before `to_before_seq` (removing that user prompt and all
    /// subsequent events), optionally restoring workspace files back to the pre-turn checkpoint.
    RewindAgent {
        request_id: Uuid,
        agent_id: String,
        to_before_seq: u64,
        #[serde(default)]
        restore_files: bool,
        /// Optional explicit subset of workspace-relative paths to restore when `restore_files` is true.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        restore_paths: Option<Vec<String>>,
    },
    /// Authoritative post-rewind timeline replacement broadcast to all subscribed clients.
    AgentRewound {
        #[serde(default)]
        request_id: Option<Uuid>,
        agent: Box<AgentSummary>,
        to_before_seq: u64,
        events: Vec<TimelineEvent>,
        #[serde(default)]
        restored_files: u32,
        #[serde(default)]
        restored_prompt: Option<String>,
        #[serde(default)]
        notice: Option<String>,
    },
    ResolvePermission {
        request_id: Uuid,
        agent_id: String,
        permission_request_id: String,
        decision: String,
        /// When `true`, this resolution was initiated by an agent/router MCP tool (not a human)
        /// and MUST route through the daemon's agent-originated guard (forbidding `allow_always`
        /// and human-only plan approval gates).
        #[serde(default, skip_serializing_if = "wire_is_false")]
        agent_originated: bool,
    },
    /// Attach a Personal Agent recommendation (`allow` or `deny` + reason) to a pending
    /// permission without resolving the underlying driver gate.
    RecommendPermission {
        request_id: Uuid,
        agent_id: String,
        permission_request_id: String,
        decision: String,
        reason: String,
    },
    /// List recent Personal Agent / Guardian / permission-rule decisions from the host's
    /// signed security audit chain (`category = "personal_agent_decision"`).
    ListPersonalAgentActivity {
        request_id: Uuid,
        limit: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        since_ms: Option<i64>,
    },
    /// Response to `ListPersonalAgentActivity`, ordered newest-first (`seq DESC`).
    PersonalAgentActivitySnapshot {
        request_id: Uuid,
        entries: Vec<PersonalAgentActivityEntry>,
    },
    /// Resolve a pending structured plan approval gate (`ExitPlanMode`, Codex Plan Mode,
    /// Antigravity plan review, or ACP plan approval).
    ResolvePlanApproval {
        request_id: Uuid,
        agent_id: String,
        permission_request_id: String,
        action: PlanApprovalAction,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        edited_plan_markdown: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        feedback: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        target_mode: Option<SessionMode>,
    },
    AnswerQuestion {
        request_id: Uuid,
        agent_id: String,
        question_request_id: String,
        answers: Vec<Vec<String>>,
    },
    Ack {
        request_id: Uuid,
    },

    // Sequenced Timeline Sync
    SubscribeTimeline {
        request_id: Uuid,
        agent_id: String,
        /// Client passes its local SQLite cursor for instant catch-up without full reload.
        since_seq: u64,
        /// When `since_seq == 0` and set, return only the latest `tail_limit` events (tail-first).
        /// An explicit open with a saved cursor can set this to request the outline alongside incremental events.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tail_limit: Option<u32>,
    },
    TimelineCatchup {
        request_id: Uuid,
        agent_id: String,
        events: Vec<TimelineEvent>,
        has_more: bool,
        #[serde(default)]
        has_older_history: bool,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        outline_prompts: Vec<TimelineOutlinePrompt>,
    },
    FetchTimelineBefore {
        request_id: Uuid,
        agent_id: String,
        before_seq: u64,
        #[serde(default)]
        limit: u32,
    },
    TimelineHistoryPage {
        request_id: Uuid,
        agent_id: String,
        events: Vec<TimelineEvent>,
        has_more_older: bool,
    },
    TimelineLive {
        event: Box<TimelineEvent>,
    },
    ConfigureHostRelay {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        relay_url: Option<String>,
    },
    HostRelayConfigured {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        relay_url: Option<String>,
    },

    // Detached PTY Terminals
    ListTerminals {
        request_id: Uuid,
    },
    TerminalsSnapshot {
        request_id: Uuid,
        terminals: Vec<TerminalSummary>,
    },
    CreateTerminal {
        request_id: Uuid,
        cwd: String,
        title: Option<String>,
        cols: u16,
        rows: u16,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        slot: Option<u8>,
    },
    AttachTerminal {
        request_id: Uuid,
        terminal_id: String,
        slot: u8,
    },
    TerminalAttached {
        request_id: Uuid,
        terminal: TerminalSummary,
        slot: u8,
    },
    KillTerminal {
        request_id: Uuid,
        terminal_id: String,
    },
    CaptureTerminal {
        request_id: Uuid,
        terminal_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        lines: Option<u32>,
    },
    TerminalCaptured {
        request_id: Uuid,
        terminal_id: String,
        text: String,
    },
    SendTerminalKeys {
        request_id: Uuid,
        terminal_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        text: Option<String>,
        #[serde(default)]
        keys: Vec<String>,
    },

    // Agent Profiles
    ListProfiles {
        request_id: Uuid,
    },
    ProfilesSnapshot {
        request_id: Uuid,
        profiles: Vec<AgentProfile>,
    },
    UpsertProfile {
        request_id: Uuid,
        profile: Box<AgentProfile>,
    },
    ProfileUpserted {
        request_id: Uuid,
        profile: Box<AgentProfile>,
    },
    DeleteProfile {
        request_id: Uuid,
        profile_id: String,
    },

    // Schedules & Heartbeats
    ListSchedules {
        request_id: Uuid,
        #[serde(default)]
        include_completed: bool,
    },
    SchedulesSnapshot {
        request_id: Uuid,
        schedules: Vec<ScheduleSpec>,
    },
    CreateSchedule(Box<CreateScheduleRequest>),
    ScheduleCreated {
        request_id: Uuid,
        schedule: Box<ScheduleSpec>,
    },
    ScheduleUpdated {
        schedule: Box<ScheduleSpec>,
    },
    ScheduleDeleted {
        schedule_id: String,
    },
    UpdateSchedule(Box<UpdateScheduleRequest>),
    PauseSchedule {
        request_id: Uuid,
        schedule_id: String,
    },
    ResumeSchedule {
        request_id: Uuid,
        schedule_id: String,
    },
    RunScheduleOnce {
        request_id: Uuid,
        schedule_id: String,
    },
    DeleteSchedule {
        request_id: Uuid,
        schedule_id: String,
    },
    ListScheduleRuns {
        request_id: Uuid,
        schedule_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        limit: Option<u32>,
    },
    ScheduleRunsSnapshot {
        request_id: Uuid,
        schedule_id: String,
        runs: Vec<ScheduleRunRecord>,
    },

    // Daemon-to-Daemon Connected Hosts (Cross-Host Orchestration)
    ListConnectedHosts {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mesh_id: Option<String>,
    },
    ConnectedHostsSnapshot {
        request_id: Uuid,
        hosts: Vec<ConnectedHostSummary>,
    },
    AddConnectedHost {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        label: Option<String>,
        pairing_uri: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ssh_alias: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        remote_daemon_port: Option<u16>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mesh_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        token_id: Option<String>,
    },
    ConnectedHostAdded {
        request_id: Uuid,
        host: Box<ConnectedHostSummary>,
    },
    ConnectedHostUpdated {
        host: Box<ConnectedHostSummary>,
    },
    ConnectedHostRemoved {
        registration_id: String,
    },
    UpdateConnectedHost {
        request_id: Uuid,
        registration_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        label: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        enabled: Option<bool>,
    },
    RemoveConnectedHost {
        request_id: Uuid,
        registration_id: String,
    },
    /// Declarative LWW synchronization of all peers belonging to a single logical Mesh.
    SyncMeshMembers {
        request_id: Uuid,
        mesh_id: String,
        #[serde(default)]
        members: Vec<MeshMemberSpec>,
        #[serde(default)]
        removed_hosts: HashMap<String, i64>,
    },
    /// Master-only migration of existing agents and schedules from `from_mesh_id` to `to_mesh_id`
    /// when the host owner's active Fleet Mesh transitions (e.g., Cloud Sync canonical `fleet_id`
    /// convergence or fleet expansion).
    MigrateMeshScope {
        request_id: Uuid,
        from_mesh_id: String,
        to_mesh_id: String,
    },
    MeshScopeMigrated {
        request_id: Uuid,
        from_mesh_id: String,
        to_mesh_id: String,
        migrated_agents: u32,
        migrated_schedules: u32,
    },
    /// Mint a revocable, least-privilege Scoped Mesh Token allowing `peer_host_id` to connect
    /// as a peer within `mesh_id` without receiving the host's master `pairing_secret`.
    IssueMeshToken {
        request_id: Uuid,
        mesh_id: String,
        peer_host_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        label: Option<String>,
        #[serde(default)]
        allowed_host_ids: Vec<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ttl_secs: Option<u64>,
    },
    MeshTokenIssued {
        request_id: Uuid,
        token: Box<MeshTokenSummary>,
        secret: String,
    },
    ListMeshTokens {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mesh_id: Option<String>,
    },
    MeshTokensSnapshot {
        request_id: Uuid,
        tokens: Vec<MeshTokenSummary>,
    },
    RevokeMeshToken {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        token_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mesh_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        peer_host_id: Option<String>,
    },

    // Host Orchestration Config & Bundled Skills
    GetOrchestrationConfig {
        request_id: Uuid,
    },
    OrchestrationConfigSnapshot {
        request_id: Uuid,
        config: OrchestrationConfig,
    },
    UpdateOrchestrationConfig {
        request_id: Uuid,
        config: OrchestrationConfig,
    },
    /// Synchronize the user's account-wide default session permission mode to this host without
    /// overwriting host-local orchestration fields (e.g. idle timeout or startup resume).
    SetAccountDefaultMode {
        request_id: Uuid,
        mode: SessionMode,
        /// Monotonic client timestamp (ms since Unix epoch) for last-write-wins conflict resolution.
        /// `0` applies only if this host has no persisted default yet.
        #[serde(default)]
        updated_at_ms: i64,
    },

    // Personal Router ("Chief-of-Staff / 分工师") & Multi-Host Fleet Router Discovery
    GetPersonalRouterStatus {
        request_id: Uuid,
    },
    PersonalRouterStatusSnapshot {
        request_id: Uuid,
        status: Box<RouterStatusSnapshot>,
    },
    ConfigurePersonalRouter {
        request_id: Uuid,
        config: Box<PersonalRouterConfig>,
        /// Optional secret for outbound external Hermes webhook (never returned in snapshots).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        external_webhook_secret: Option<String>,
        /// When `true` and `config.enabled == true`, immediately create/resume the canonical Router agent.
        #[serde(default)]
        activate: bool,
    },
    ProbeRouterCapabilities {
        request_id: Uuid,
    },
    RouterCapabilitiesResponse {
        request_id: Uuid,
        capabilities: Box<RouterHostCapabilities>,
    },
    DiscoverFleetRouterHosts {
        request_id: Uuid,
    },
    FleetRouterHostsSnapshot {
        request_id: Uuid,
        hosts: Vec<RouterHostCapabilities>,
    },
    ExportHermesBridgeConfig {
        request_id: Uuid,
    },
    HermesBridgeConfigResponse {
        request_id: Uuid,
        bundle: Box<HermesBridgeBundle>,
    },
    InspectProjectContext {
        request_id: Uuid,
        cwd: String,
    },
    ProjectContextResponse {
        request_id: Uuid,
        context: Box<ProjectContextPacket>,
    },

    ListOrchestrationSkills {
        request_id: Uuid,
    },
    OrchestrationSkillsSnapshot {
        request_id: Uuid,
        skills: Vec<OrchestrationSkillInfo>,
    },
    SyncOrchestrationSkills {
        request_id: Uuid,
        skill_ids: Vec<String>,
    },

    // Skills Ecosystem & Managed Skills CRUD
    ListManagedSkills {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    ManagedSkillsSnapshot {
        request_id: Uuid,
        skills: Vec<ManagedSkillRecord>,
    },
    ReadManagedSkill {
        request_id: Uuid,
        skill_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    ManagedSkillContentResponse {
        request_id: Uuid,
        skill_id: String,
        content: String,
        etag: String,
    },
    UpsertManagedSkill(Box<UpsertManagedSkillRequest>),
    ToggleManagedSkill {
        request_id: Uuid,
        skill_id: String,
        enabled: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    DeleteManagedSkill {
        request_id: Uuid,
        skill_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    ImportManagedSkill {
        request_id: Uuid,
        scope: SkillWriteScope,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
        source_markdown_or_path: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        slug_override: Option<String>,
        /// Optimistic version check for an explicit replace of an existing skill.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_etag: Option<String>,
        /// Create-only intent: refuse to overwrite an existing skill at the resolved slug.
        /// Defaults to `false` for wire compatibility with older peers.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        create_only: bool,
    },

    // System Keep-Awake (OS Sleep Prevention)
    GetKeepAwakeStatus {
        request_id: Uuid,
    },
    KeepAwakeStatusSnapshot {
        request_id: Uuid,
        status: KeepAwakeStatus,
    },
    KeepAwakeStatusUpdated {
        status: KeepAwakeStatus,
    },

    // Provider-Native Subagent Observability
    ListProviderSubagents {
        request_id: Uuid,
        parent_agent_id: String,
    },
    ProviderSubagentsSnapshot {
        request_id: Uuid,
        parent_agent_id: String,
        subagents: Vec<ProviderSubagentDescriptor>,
    },
    ProviderSubagentUpdated {
        subagent: Box<ProviderSubagentDescriptor>,
    },
    SubscribeProviderSubagent {
        request_id: Uuid,
        parent_agent_id: String,
        subagent_id: String,
        since_seq: u64,
        /// Exclusive event position for subsequent pages of this catchup.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        after_seq: Option<u64>,
    },
    ProviderSubagentTimelineCatchup {
        request_id: Uuid,
        parent_agent_id: String,
        subagent_id: String,
        events: Vec<ProviderSubagentEvent>,
        has_more: bool,
        /// Bounds used to read this page. Absent on older daemons.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        page: Option<ProviderSubagentPageCursor>,
    },
    ProviderSubagentTimelineLive {
        event: Box<ProviderSubagentEvent>,
    },

    // Quotas & Provider Model Catalogs
    RefreshQuotas {
        request_id: Uuid,
    },
    QuotaReport {
        request_id: Option<Uuid>,
        snapshots: Vec<ProviderQuotaSnapshot>,
    },
    ListProviderModels {
        request_id: Uuid,
        #[serde(default)]
        force_refresh: bool,
    },
    ProviderModelsSnapshot {
        request_id: Uuid,
        catalogs: Vec<ProviderModelCatalog>,
    },

    // Remote Attachment Staging (Chunked to stay far below 16 MiB Zstd cap)
    StageAttachmentChunk {
        request_id: Uuid,
        upload_id: String,
        filename: String,
        chunk_index: u32,
        total_chunks: u32,
        data_b64: String,
    },
    AttachmentStaged {
        request_id: Uuid,
        upload_id: String,
        chunk_index: u32,
        completed: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        path: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        filename: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        size_bytes: Option<u64>,
    },

    // Ephemeral Side Question (/btw — warm, read-only, zero main-thread history pollution)
    AskSideQuestion(Box<AskSideQuestionRequest>),
    WarmSideSession {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent_id: Option<String>,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thread_key: Option<String>,
        provider: ProviderKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        acp_agent_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<ReasoningEffort>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        fast_mode: Option<bool>,
    },
    SideSessionWarmed {
        request_id: Uuid,
        scope_key: String,
        strategy: SideQuestionContextStrategy,
        synced_parent_seq: u64,
        warm: bool,
    },
    CancelSideQuestion {
        request_id: Uuid,
        target_request_id: Uuid,
    },
    GetSideQuestionThread {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent_id: Option<String>,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thread_key: Option<String>,
    },
    SideQuestionThreadLoaded {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thread: Option<Box<SideQuestionThreadSnapshot>>,
    },
    ResetSideQuestionThread {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent_id: Option<String>,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thread_key: Option<String>,
        #[serde(default)]
        clear_history: bool,
    },
    PromoteSideQuestionToSession {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent_id: Option<String>,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thread_key: Option<String>,
        #[serde(default)]
        target: Box<ForkTarget>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        initial_prompt: Option<String>,
    },
    SideQuestionEvent {
        request_id: Uuid,
        scope_key: String,
        side_thread_id: String,
        entry_id: String,
        event: Box<SideQuestionEventPayload>,
    },
    SideQuestionDelta {
        request_id: Uuid,
        text_delta: String,
    },
    SideQuestionDone {
        request_id: Uuid,
        full_text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },

    // Host-Authoritative Multi-Device Sync (Projects, Project Order, Sort Mode)
    GetHostSyncState {
        request_id: Uuid,
    },
    HostSyncStateSnapshot {
        request_id: Uuid,
        state: Box<HostSyncState>,
    },
    HostSyncStateUpdated {
        state: Box<HostSyncState>,
    },
    UpsertHostProject {
        request_id: Uuid,
        project: HostProjectEntry,
    },
    DeleteHostProject {
        request_id: Uuid,
        project_id: String,
    },
    SetHostProjectOrder {
        request_id: Uuid,
        project_order: Vec<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        project_sort_mode: Option<String>,
    },
    /// Merge strongly-typed cross-device UI preferences into the daemon (`host_kv["client_ui_prefs_v2"]`)
    /// using deterministic field-level LWW and broadcast `HostSyncStateUpdated` to all connected clients.
    MergeHostClientUiPrefs {
        request_id: Uuid,
        prefs: Box<ClientUiPrefsState>,
    },
    /// Reorder pinned agents on this host (`ordered_agent_ids` from top to bottom) and broadcast
    /// updated `AgentSummary` rows to all connected clients.
    ReorderPinnedAgents {
        request_id: Uuid,
        ordered_agent_ids: Vec<String>,
        #[serde(default)]
        updated_at_ms: i64,
    },

    // Real-Time Multi-Device Live Composer Draft & Pre-Creation Config Sync (Ephemeral In-Memory)
    /// Fire-and-forget live composer text/config update from a client (no `Ack` round-trip).
    SyncComposerDraft {
        scope_key: String,
        #[serde(default)]
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        config: Option<Box<ComposerDraftConfig>>,
        #[serde(default)]
        client_id: String,
        #[serde(default)]
        client_seq: u64,
        #[serde(default)]
        updated_at_ms: i64,
    },
    /// Optional explicit pull of all active live composer drafts on this host.
    ListComposerDrafts,
    /// Broadcast by daemon to all OTHER connected sessions whenever a draft changes or clears.
    ComposerDraftUpdated {
        draft: Box<ComposerDraftState>,
    },
    /// Snapshot of currently active (non-empty) composer drafts pushed on connect or `ListComposerDrafts`.
    ComposerDraftsSnapshot {
        drafts: Vec<ComposerDraftState>,
    },

    // Mission Workspace Collaboration (Shared Blackboard, Activity/Conflict Feed, Clustering & Moves)
    GetWorkspaceBoard {
        request_id: Uuid,
        workspace_id: String,
    },
    WorkspaceBoardSnapshot {
        request_id: Uuid,
        board: WorkspaceBoardSnapshot,
        /// `true` when `UpdateWorkspaceBoard` with `expected_revision` failed CAS and `board`
        /// returns the authoritative live snapshot without applying the stale write.
        #[serde(default)]
        conflict: bool,
    },
    UpdateWorkspaceBoard {
        request_id: Uuid,
        workspace_id: String,
        /// Full Markdown replacement when `section` is `None`, or section body when `section` is `Some`.
        content: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        section: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        updated_by: Option<String>,
        /// Optional optimistic concurrency check. Normal saves pass `Some(base_revision)` (including
        /// `Some(0)`); only explicit force overwrites or legacy clients pass `None`.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_revision: Option<u64>,
    },
    WorkspaceBoardUpdated {
        board: WorkspaceBoardSnapshot,
    },
    ListWorkspaceEvents {
        request_id: Uuid,
        workspace_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        limit: Option<u32>,
    },
    WorkspaceEventsSnapshot {
        request_id: Uuid,
        workspace_id: String,
        events: Vec<WorkspaceEventRecord>,
    },
    WorkspaceEventRecorded {
        event: WorkspaceEventRecord,
    },
    UpdateWorkspaceGoal {
        request_id: Uuid,
        workspace_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mission_goal: Option<String>,
    },
    /// Archive the current Shared Blackboard (`BOARD.md`) to on-disk `BOARD.history.md`,
    /// write a clean board with `new_goal` and optional `keep_notes`, and advance the
    /// workspace conflict-radar watermark while leaving sidebar Conversations untouched.
    ResetWorkspaceBoard {
        request_id: Uuid,
        workspace_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        new_goal: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        keep_notes: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        updated_by: Option<String>,
    },
    /// Resolve active Conflict Radar alert(s) in a workspace (single `file_path` or all when `None`).
    ResolveWorkspaceConflict {
        request_id: Uuid,
        workspace_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        file_path: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        resolution: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        resolved_by: Option<String>,
    },
    /// Explicitly reclaim/harvest a completed `Conversation` (triggered ONLY by user button or command):
    /// distills concise summary notes (optionally into the Workspace `BOARD.md`) and archives the thread.
    HarvestConversation {
        request_id: Uuid,
        agent_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        summary_note: Option<String>,
        #[serde(default)]
        append_to_workspace_board: bool,
    },
    ConversationHarvested {
        request_id: Uuid,
        agent_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        workspace_id: Option<String>,
        summary: String,
    },
    MoveAgentToWorkspace {
        request_id: Uuid,
        agent_id: String,
        /// Target workspace ID; `None` splits the agent into a fresh curated Mission Workspace (or unfiled inbox when `make_unclassified == true`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        target_workspace_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        new_workspace_title: Option<String>,
        /// When `true`, removes the agent from its curated Mission Workspace and places it in the unfiled inbox.
        #[serde(default)]
        make_unclassified: bool,
    },
    MergeWorkspaces {
        request_id: Uuid,
        source_workspace_id: String,
        target_workspace_id: String,
    },
    DismissClusterSuggestion {
        request_id: Uuid,
        agent_id: String,
    },
    /// Trigger AI-assisted classification & semantic summarization for unclassified sessions in a project.
    OrganizeProjectWorkspaces {
        request_id: Uuid,
        project_root: String,
        #[serde(default)]
        agent_ids: Vec<String>,
        #[serde(default = "wire_default_true")]
        auto_apply: bool,
    },
    /// Trigger AI-assisted semantic tab handle & 1-line live summary update for a single conversation.
    SummarizeAgent {
        request_id: Uuid,
        agent_id: String,
    },
    /// Broadcast progress/completion update for AI workspace organization.
    WorkspaceOrganizeProgress {
        event: WorkspaceOrganizeEvent,
    },

    // Universal ACP Agent Registry & Live Probing
    ListAcpAgents {
        request_id: Uuid,
    },
    AcpAgentsSnapshot {
        request_id: Uuid,
        agents: Vec<AcpAgentAvailability>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        warning: Option<String>,
    },
    UpsertCustomAcpAgent {
        request_id: Uuid,
        spec: Box<AcpAgentSpec>,
    },
    DeleteCustomAcpAgent {
        request_id: Uuid,
        agent_id: String,
    },
    TestAcpAgent {
        request_id: Uuid,
        agent_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    AcpAgentProbeResult {
        request_id: Uuid,
        result: Box<AcpProbeResult>,
    },
    RefreshAcpRegistry {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        registry_url: Option<String>,
    },

    // Bidirectional Git Worktree <-> Local Handoff (Preview & Atomic Execution)
    PreviewWorktreeHandoff {
        request_id: Uuid,
        workspace_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_agent_id: Option<String>,
        direction: WorktreeHandoffDirection,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        target_workspace_id: Option<String>,
        #[serde(default = "wire_default_true")]
        include_committed: bool,
    },
    WorktreeHandoffPreviewResult {
        request_id: Uuid,
        preview: Box<WorktreeHandoffPreview>,
    },
    ExecuteWorktreeHandoff {
        request_id: Uuid,
        workspace_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_agent_id: Option<String>,
        direction: WorktreeHandoffDirection,
        mode: WorktreeHandoffMode,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        target_workspace_id: Option<String>,
        #[serde(default = "wire_default_true")]
        include_committed: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        branch: Option<String>,
        #[serde(default)]
        allow_three_way_conflicts: bool,
    },
    WorktreeHandoffExecuted {
        request_id: Uuid,
        outcome: Box<WorktreeHandoffOutcome>,
    },

    // First-Class Artifacts & SEP-1865 MCP Apps
    ListArtifacts {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        workspace_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent_id: Option<String>,
    },
    ArtifactsSnapshot {
        request_id: Uuid,
        artifacts: Vec<ArtifactSummary>,
    },
    GetArtifact {
        request_id: Uuid,
        artifact_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        version: Option<u32>,
    },
    ArtifactContent {
        request_id: Uuid,
        artifact: Box<ArtifactDetail>,
    },
    UpsertArtifact(Box<UpsertArtifactRequest>),
    ArtifactUpdated {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        request_id: Option<Uuid>,
        artifact: Box<ArtifactSummary>,
    },
    DeleteArtifact {
        request_id: Uuid,
        artifact_id: String,
    },
    ArtifactDeleted {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        request_id: Option<Uuid>,
        artifact_id: String,
    },
    /// Read a SEP-1865 `ui://` resource strictly scoped to the owning external MCP server and
    /// persisted workspace of `artifact_id` (and optional historical `artifact_version`).
    ReadMcpResource {
        request_id: Uuid,
        artifact_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        artifact_version: Option<u32>,
        uri: String,
    },
    McpResourceResponse {
        request_id: Uuid,
        server_name: String,
        uri: String,
        content: Box<McpResourceContent>,
    },
    /// Invoke a tool on the external MCP server that owns `artifact_id` (and optional `artifact_version`),
    /// resolved strictly inside the artifact's persisted workspace.
    CallArtifactMcpTool {
        request_id: Uuid,
        artifact_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        artifact_version: Option<u32>,
        tool_name: String,
        #[serde(default)]
        arguments: serde_json::Value,
    },
    ArtifactMcpToolResponse {
        request_id: Uuid,
        artifact_id: String,
        tool_name: String,
        outcome: McpToolCallOutcome,
    },

    // Project Instruction Hierarchy Discovery & Atomic Editing
    ListInstructionFiles {
        request_id: Uuid,
        cwd: String,
    },
    InstructionFilesSnapshot {
        request_id: Uuid,
        cwd: String,
        files: Vec<InstructionFileEntry>,
        #[serde(default)]
        total_tokens: u32,
        #[serde(default)]
        merged_preview: String,
    },
    ReadInstructionFile {
        request_id: Uuid,
        cwd: String,
        path: String,
    },
    InstructionFileContentResponse {
        request_id: Uuid,
        cwd: String,
        path: String,
        content: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        etag: Option<String>,
        exists: bool,
    },
    SaveInstructionFile {
        request_id: Uuid,
        cwd: String,
        path: String,
        content: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_etag: Option<String>,
    },
    InstructionFileSavedResponse {
        request_id: Uuid,
        cwd: String,
        path: String,
        etag: String,
        size_bytes: u64,
        approx_tokens: u32,
    },

    // External MCP Server Manager (stdio + Streamable HTTP/SSE + live probe)
    ListExternalMcpServers {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    ExternalMcpServersSnapshot {
        request_id: Uuid,
        servers: Vec<ExternalMcpServerRecord>,
    },
    UpsertExternalMcpServer {
        request_id: Uuid,
        scope: McpWriteScope,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
        name: String,
        transport: Box<McpTransportKind>,
        #[serde(default)]
        env: BTreeMap<String, String>,
        #[serde(default)]
        headers: BTreeMap<String, String>,
        #[serde(default)]
        keep_existing_secrets: bool,
        #[serde(default = "wire_default_true")]
        enabled: bool,
        /// Create-only intent: refuse to replace an existing server with the same name in the
        /// target scope. Defaults to `false` for wire compatibility with older peers.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        create_only: bool,
    },
    ToggleExternalMcpServer {
        request_id: Uuid,
        server_id: String,
        enabled: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    DeleteExternalMcpServer {
        request_id: Uuid,
        server_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    ProbeExternalMcpServer {
        request_id: Uuid,
        server_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    ExternalMcpProbeResponse {
        request_id: Uuid,
        server_id: String,
        result: Box<McpProbeResult>,
    },

    // Path-Scoped Glob Rules (.orbit/rules/*.md, .claude/rules/*.md, .cursor/rules/*.mdc)
    ListPathRules {
        request_id: Uuid,
        cwd: String,
    },
    PathRulesSnapshot {
        request_id: Uuid,
        cwd: String,
        rules: Vec<PathScopedRule>,
        #[serde(default)]
        total_always_tokens: u32,
        #[serde(default)]
        token_budget_warning: bool,
    },
    UpsertPathRule(Box<UpsertPathRuleRequest>),
    DeletePathRule {
        request_id: Uuid,
        cwd: String,
        path: String,
    },
    MatchPathRules {
        request_id: Uuid,
        cwd: String,
        #[serde(default)]
        active_paths: Vec<String>,
        #[serde(default)]
        manual_rule_names: Vec<String>,
    },
    MatchedPathRulesResponse {
        request_id: Uuid,
        cwd: String,
        #[serde(default)]
        matched: Vec<MatchedRuleSummary>,
        #[serde(default)]
        injected_markdown: String,
        #[serde(default)]
        total_tokens: u32,
    },

    // Host-local WASM extensions. "op" is already the wire envelope discriminator.
    ListPlugins {
        request_id: Uuid,
    },
    PluginsList {
        request_id: Uuid,
        plugins: Vec<InstalledPluginView>,
    },
    InstallPlugin {
        request_id: Uuid,
        source: String,
        #[serde(default)]
        enable: bool,
    },
    PluginInstalled {
        request_id: Uuid,
        plugin: Box<InstalledPluginView>,
    },
    SetPluginEnabled {
        request_id: Uuid,
        plugin_id: String,
        enabled: bool,
    },
    UninstallPlugin {
        request_id: Uuid,
        plugin_id: String,
    },
    InvokePluginOp {
        request_id: Uuid,
        plugin_id: String,
        #[serde(rename = "operation")]
        op: String,
        cwd: Option<String>,
        #[serde(default)]
        input: serde_json::Value,
    },
    PluginOpResult {
        request_id: Uuid,
        plugin_id: String,
        #[serde(rename = "operation")]
        op: String,
        result: serde_json::Value,
    },
    RenderPluginUi {
        request_id: Uuid,
        plugin_id: String,
        slot: OrbitPluginUiSlot,
        cwd: Option<String>,
        action_id: Option<String>,
        payload: Option<serde_json::Value>,
    },
    PluginUiRendered {
        request_id: Uuid,
        plugin_id: String,
        spec: OrbitPluginUiSpec,
    },

    // Pure-Rust LSP Language Server Integration
    ListLspServers {
        request_id: Uuid,
        cwd: String,
    },
    LspServersSnapshot {
        request_id: Uuid,
        cwd: String,
        servers: Vec<LspServerStatus>,
    },
    LspQuerySymbols {
        request_id: Uuid,
        cwd: String,
        query: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        path: Option<String>,
        #[serde(default = "wire_default_lsp_limit")]
        limit: u32,
    },
    LspSymbolsResponse {
        request_id: Uuid,
        cwd: String,
        symbols: Vec<LspSymbolInfo>,
    },
    LspGetDiagnostics {
        request_id: Uuid,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        path: Option<String>,
    },
    LspDiagnosticsResponse {
        request_id: Uuid,
        cwd: String,
        diagnostics: Vec<LspDiagnostic>,
    },
    LspGotoDefinition {
        request_id: Uuid,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
    },
    LspLocationsResponse {
        request_id: Uuid,
        cwd: String,
        locations: Vec<LspLocation>,
    },
    LspHover {
        request_id: Uuid,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        content: Option<String>,
    },
    LspHoverResponse {
        request_id: Uuid,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        hover: Option<LspHoverInfo>,
    },
    LspReferences {
        request_id: Uuid,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        #[serde(default = "wire_default_true")]
        include_declaration: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        content: Option<String>,
    },
    LspReferencesResponse {
        request_id: Uuid,
        cwd: String,
        references: Vec<LspReferenceLocation>,
    },
    LspCompletion {
        request_id: Uuid,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        trigger_character: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        content: Option<String>,
    },
    LspCompletionResponse {
        request_id: Uuid,
        cwd: String,
        items: Vec<LspCompletionItem>,
    },
    LspCodeActionRequest {
        request_id: Uuid,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        end_line: u32,
        end_col: u32,
        #[serde(default)]
        diagnostics: Vec<LspDiagnostic>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        content: Option<String>,
    },
    LspCodeActionResponse {
        request_id: Uuid,
        cwd: String,
        actions: Vec<LspCodeAction>,
    },
    LspRename {
        request_id: Uuid,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        new_name: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        content: Option<String>,
    },
    LspApplyWorkspaceEdit {
        request_id: Uuid,
        cwd: String,
        edit: LspWorkspaceEdit,
    },
    LspWorkspaceEditResponse {
        request_id: Uuid,
        cwd: String,
        result: LspWorkspaceEditResult,
    },
    RestartLspServer {
        request_id: Uuid,
        cwd: String,
        server_id: String,
    },

    GetSandboxConfig {
        request_id: Uuid,
    },
    UpdateSandboxConfig {
        request_id: Uuid,
        sandbox_policy: Option<SandboxPolicy>,
    },
    SandboxConfig {
        request_id: Uuid,
        sandbox_policy: Option<SandboxPolicy>,
    },
    GetAuditChainStatus {
        request_id: Uuid,
    },
    AuditChainStatus {
        request_id: Uuid,
        verification: AuditChainVerification,
    },
    ExportAuditChain {
        request_id: Uuid,
        #[serde(default)]
        after_seq: u64,
    },
    AuditChainExport {
        request_id: Uuid,
        jsonl: String,
        next_after_seq: Option<u64>,
    },
    ExportDiagnosticBundle {
        request_id: Uuid,
    },
    DiagnosticBundleReady {
        request_id: Uuid,
        bundle: serde_json::Value,
    },
    CompactAgentContext {
        request_id: Uuid,
        agent_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        focus: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        follow_up_prompt: Option<String>,
    },
    InspectExternalIdeMigration {
        request_id: Uuid,
        from: Option<String>,
        cwd: Option<String>,
        #[serde(default)]
        conflict: MigrationConflict,
    },
    ExecuteExternalIdeMigration {
        request_id: Uuid,
        from: Option<String>,
        cwd: Option<String>,
        #[serde(default)]
        conflict: MigrationConflict,
    },
    ExternalIdeMigrationResult {
        request_id: Uuid,
        items: serde_json::Value,
    },
    // Usage Insights, Cost Ledger & Context Occupancy Telemetry
    GetSessionUsage {
        request_id: Uuid,
        agent_id: String,
    },
    SessionUsageResponse {
        request_id: Uuid,
        usage: SessionUsage,
    },
    GetUsageInsights {
        request_id: Uuid,
        #[serde(default = "wire_default_usage_days")]
        days: u32,
    },
    UsageInsightsResponse {
        request_id: Uuid,
        snapshot: Box<UsageInsightsSnapshot>,
    },
    GetContextOccupancy {
        request_id: Uuid,
        agent_id: String,
    },
    ContextOccupancyResponse {
        request_id: Uuid,
        breakdown: ContextOccupancyBreakdown,
    },
    GetSessionTelemetry {
        request_id: Uuid,
        agent_id: String,
    },
    SessionTelemetryResponse {
        request_id: Uuid,
        telemetry: Box<SessionTelemetrySnapshot>,
    },
    SessionTelemetryUpdated {
        telemetry: Box<SessionTelemetrySnapshot>,
    },
    /// Authenticated read-only reconciliation query for a runtime control operation `op_id`
    /// (`ctrl_...`) returned in control timeout/reconciliation errors (`R38-05`).
    GetControlOperationStatus {
        #[serde(default, deserialize_with = "deserialize_uuid_or_null")]
        request_id: Uuid,
        op_id: String,
    },
    /// Authenticated read-only response carrying the aggregate and per-sub-item state of a
    /// persisted runtime control operation (`R38-05`).
    ControlOperationStatus {
        #[serde(default, deserialize_with = "deserialize_uuid_or_null")]
        request_id: Uuid,
        #[serde(flatten)]
        status: ControlOperationStatusView,
    },

    // Deterministic Lifecycle Hooks (`$ORBIT_HOME/hooks.json` & `<cwd>/.orbit/hooks.json`)
    ListLifecycleHooks {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
    },
    LifecycleHooksSnapshot {
        request_id: Uuid,
        hooks: Vec<LifecycleHookRule>,
        #[serde(default)]
        recent_executions: Vec<HookExecutionRecord>,
        #[serde(default)]
        project_hooks_trusted: bool,
    },
    UpsertLifecycleHook {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
        hook: Box<LifecycleHookRule>,
    },
    DeleteLifecycleHook {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
        hook_id: String,
        scope: HookScope,
    },
    SetProjectHooksTrust {
        request_id: Uuid,
        cwd: String,
        trusted: bool,
    },
    TestLifecycleHook {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
        hook_id: String,
        #[serde(default)]
        sample_payload: serde_json::Value,
    },
    HookTestResultResponse {
        request_id: Uuid,
        record: Box<HookExecutionRecord>,
    },

    // Early-Wakeup One-Shot Conditional Timers
    CreateConditionalTimer {
        request_id: Uuid,
        agent_id: String,
        duration_seconds: u64,
        prompt: String,
        #[serde(default)]
        condition: TimerCondition,
    },
    ConditionalTimerCreated {
        request_id: Uuid,
        timer: Box<ConditionalTimerRecord>,
    },
    ListConditionalTimers {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent_id: Option<String>,
        #[serde(default)]
        include_resolved: bool,
    },
    ConditionalTimersSnapshot {
        request_id: Uuid,
        timers: Vec<ConditionalTimerRecord>,
    },
    CancelConditionalTimer {
        request_id: Uuid,
        timer_id: String,
    },
    FireConditionalTimerNow {
        request_id: Uuid,
        timer_id: String,
    },
    ConditionalTimerUpdated {
        request_id: Uuid,
        timer: Box<ConditionalTimerRecord>,
    },
    ConditionalTimerEvent {
        timer: Box<ConditionalTimerRecord>,
    },

    GetFimConfig {
        #[serde(default, skip_serializing_if = "Uuid::is_nil")]
        request_id: Uuid,
    },
    UpdateFimConfig {
        #[serde(default, skip_serializing_if = "Uuid::is_nil")]
        request_id: Uuid,
        config: FimConfig,
    },
    FimConfigState {
        #[serde(default, skip_serializing_if = "Uuid::is_nil")]
        request_id: Uuid,
        config: FimConfig,
    },
    PredictInlineEdit {
        request_id: Uuid,
        cwd: String,
        file_path: String,
        language: Option<String>,
        prefix: String,
        suffix: String,
        cursor_line: u32,
        cursor_col: u32,
    },
    InlineEditPrediction {
        request_id: Uuid,
        completion: String,
        latency_ms: u64,
        source: String,
    },
    RunPrPatrol {
        request_id: Uuid,
        cwd: String,
        base_ref: Option<String>,
        head_ref: Option<String>,
        pr_number: Option<u64>,
        #[serde(default)]
        post_github_comments: bool,
    },
    PrPatrolCompleted {
        request_id: Uuid,
        report: Box<PrPatrolReport>,
    },

    // Guardian AI Risk-Assessment Auto-Approval Policy & Audit Log
    GetGuardianConfig {
        request_id: Uuid,
    },
    UpdateGuardianConfig {
        request_id: Uuid,
        config: GuardianPolicyConfig,
    },
    GuardianConfigSnapshot {
        request_id: Uuid,
        config: GuardianPolicyConfig,
        #[serde(default)]
        recent_audits: Vec<GuardianAuditEntry>,
    },

    // Fine-Grained Persistent Permission Rules Engine & Safe Batch Approval
    ListPermissionRules {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        project_cwd: Option<String>,
    },
    PermissionRulesSnapshot {
        request_id: Uuid,
        #[serde(default)]
        rules: Vec<PermissionRuleRecord>,
    },
    UpsertPermissionRule {
        request_id: Uuid,
        rule: UpsertPermissionRuleInput,
    },
    PermissionRuleUpdated {
        request_id: Uuid,
        rule: PermissionRuleRecord,
    },
    DeletePermissionRule {
        request_id: Uuid,
        rule_id: String,
    },
    PermissionRuleDeleted {
        request_id: Uuid,
        rule_id: String,
        deleted: bool,
    },
    ResolvePermissionsBatch {
        request_id: Uuid,
        items: Vec<(String, String)>,
        decision: String,
    },
    PermissionsBatchResolved {
        request_id: Uuid,
        resolved_count: usize,
        skipped_count: usize,
        #[serde(default)]
        skipped_reasons: Vec<BatchPermissionSkipReason>,
    },

    // --- Unattended Autonomous Goal Mode & Streaming Monitor Engine ---
    StartGoalRun {
        request_id: Uuid,
        agent_id: String,
        objective: String,
        #[serde(default)]
        criteria: Vec<String>,
        #[serde(default)]
        verify_command: Option<String>,
        #[serde(default)]
        max_iterations: Option<u32>,
        #[serde(default)]
        max_duration_secs: Option<u64>,
        #[serde(default)]
        replace_existing: bool,
        #[serde(default)]
        dispatch_initial_prompt: Option<bool>,
    },
    ListGoalRuns {
        request_id: Uuid,
        #[serde(default)]
        agent_id: Option<String>,
    },
    ControlGoalRun {
        request_id: Uuid,
        goal_id: String,
        action: GoalControlAction,
    },
    UpdateGoalRun {
        request_id: Uuid,
        goal_id: String,
        #[serde(default)]
        objective: Option<String>,
        #[serde(default)]
        criteria: Option<Vec<String>>,
        #[serde(default)]
        verify_command: Option<Option<String>>,
        #[serde(default)]
        max_iterations: Option<u32>,
        #[serde(default)]
        max_duration_secs: Option<u64>,
    },
    GoalRunUpdated {
        request_id: Uuid,
        goal: Box<GoalRunRecord>,
    },
    GoalRunsSnapshot {
        request_id: Uuid,
        goals: Vec<GoalRunRecord>,
    },
    GoalRunEvent {
        goal: Box<GoalRunRecord>,
    },
    StartMonitorWatch {
        request_id: Uuid,
        agent_id: String,
        name: String,
        kind: MonitorKind,
        #[serde(default)]
        expires_in_secs: Option<u64>,
    },
    ListMonitorWatches {
        request_id: Uuid,
        #[serde(default)]
        agent_id: Option<String>,
    },
    StopMonitorWatch {
        request_id: Uuid,
        monitor_id: String,
    },
    MonitorWatchUpdated {
        request_id: Uuid,
        monitor: Box<MonitorWatchRecord>,
    },
    MonitorWatchesSnapshot {
        request_id: Uuid,
        monitors: Vec<MonitorWatchRecord>,
    },
    MonitorWatchEvent {
        monitor: Box<MonitorWatchRecord>,
    },

    // --- External Event Triggers (GitHub, Slack, Linear, Generic Webhook + GitHub PR Polling) ---
    ListEventTriggers {
        request_id: Uuid,
    },
    EventTriggersSnapshot {
        request_id: Uuid,
        triggers: Vec<EventTriggerRecord>,
        #[serde(default)]
        recent_deliveries: Vec<EventTriggerDelivery>,
        #[serde(default)]
        base_webhook_url: String,
    },
    UpsertEventTrigger(Box<UpsertEventTriggerRequest>),
    DeleteEventTrigger {
        request_id: Uuid,
        trigger_id: String,
    },
    TestEventTrigger {
        request_id: Uuid,
        trigger_id: String,
        sample_event_type: String,
        #[serde(default)]
        sample_payload: serde_json::Value,
    },
    EventTriggerTestResponse {
        request_id: Uuid,
        delivery: Box<EventTriggerDelivery>,
    },

    // --- Pure-Rust CDP Browser Automation & Guarded Computer Use ---
    ListBrowserSessions {
        request_id: Uuid,
        #[serde(default = "wire_default_true")]
        include_screenshots: bool,
    },
    BrowserSessionsSnapshot {
        request_id: Uuid,
        sessions: Vec<BrowserSessionSummary>,
        policy: BrowserPolicyConfig,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        chrome_binary: Option<String>,
    },
    CreateBrowserSession {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        initial_url: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        headless: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        viewport_width: Option<u32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        viewport_height: Option<u32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        workspace_root: Option<String>,
    },
    BrowserSessionUpdated {
        request_id: Uuid,
        session: Box<BrowserSessionSummary>,
    },
    ExecuteBrowserAction {
        request_id: Uuid,
        session_id: String,
        action: BrowserActionRequest,
    },
    BrowserActionResponse {
        request_id: Uuid,
        session: Box<BrowserSessionSummary>,
        #[serde(default)]
        elements: Vec<BrowserElementRef>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        screenshot_base64: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        text_excerpt: Option<String>,
        #[serde(default)]
        captcha_detected: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        picked_element: Option<Box<PickedElementInfo>>,
    },
    CloseBrowserSession {
        request_id: Uuid,
        session_id: String,
    },
    UpdateBrowserPolicy {
        request_id: Uuid,
        policy: BrowserPolicyConfig,
    },

    // --- Batch CSV Fan-Out, Programmable DAG Workflows & Best-of-N Parallel Arena ---
    StartBatchFanout(Box<StartBatchFanoutRequest>),
    StartDagWorkflow {
        request_id: Uuid,
        name: String,
        cwd: String,
        steps: Vec<DagStepSpec>,
        default_provider: ProviderKind,
        default_mode: SessionMode,
        #[serde(default = "wire_default_workflow_concurrency")]
        max_concurrency: u32,
    },
    StartBestOfN(Box<StartBestOfNRequest>),
    ListWorkflowRuns {
        request_id: Uuid,
        #[serde(default)]
        include_completed: bool,
    },
    CancelWorkflowRun {
        request_id: Uuid,
        run_id: String,
    },
    SelectBestOfNWinner {
        request_id: Uuid,
        run_id: String,
        winner_step_id: String,
        #[serde(default)]
        apply_to_workspace: bool,
    },
    WorkflowRunUpdated {
        request_id: Uuid,
        run: Box<WorkflowRunRecord>,
    },
    WorkflowRunsSnapshot {
        request_id: Uuid,
        runs: Vec<WorkflowRunRecord>,
    },
    WorkflowRunEvent {
        run: Box<WorkflowRunRecord>,
    },

    // Bidirectional IM Channels (Lark / Feishu, Telegram, Slack, Discord + Remote Approvals)
    ListImChannels {
        request_id: Uuid,
    },
    ImChannelsSnapshot {
        request_id: Uuid,
        channels: Vec<ImChannelRecord>,
        bindings: Vec<ImThreadBinding>,
        base_webhook_url: String,
    },
    UpsertImChannel(Box<UpsertImChannelRequest>),
    DeleteImChannel {
        request_id: Uuid,
        channel_id: String,
    },
    TestImChannel {
        request_id: Uuid,
        channel_id: String,
        target_chat_id: String,
        message: String,
    },
    ImChannelTestResponse {
        request_id: Uuid,
        ok: bool,
        detail: String,
    },

    // Enhanced Desktop Notifications & Native Mobile Background Push (APNs / FCM / HarmonyOS Push Kit)
    RegisterPushDevice {
        request_id: Uuid,
        device_id: String,
        platform: PushPlatform,
        device_name: String,
        device_token: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        live_activity_token: Option<String>,
        #[serde(default)]
        sandbox: bool,
    },
    RegisterLiveActivityToken {
        request_id: Uuid,
        device_id: String,
        live_activity_token: Option<String>,
    },
    UnregisterPushDevice {
        request_id: Uuid,
        device_id: String,
    },
    ListPushDevices {
        request_id: Uuid,
    },
    UpdatePushPreferences {
        request_id: Uuid,
        preferences: PushPreferences,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        gateway_auth_token: Option<String>,
        #[serde(default = "wire_default_true")]
        keep_existing_gateway_token: bool,
    },
    PushDevicesSnapshot {
        request_id: Uuid,
        devices: Vec<PushDeviceRecord>,
        preferences: PushPreferences,
    },
    TestPushNotification {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        device_id: Option<String>,
    },
    PushTestResponse {
        request_id: Uuid,
        attempted: u32,
        delivered: u32,
        detail: String,
    },

    /// Request an online bridge Daemon to open an E2EE tunnel to another registered Connected Host
    /// reachable from that bridge (including LAN-only or SSH-tunneled nodes).
    PeerBridgeOpen {
        request_id: Uuid,
        bridge_id: Uuid,
        target_host_id: String,
    },
    /// Bridge Daemon opened the upstream `/ws/e2ee` stream and is ready to forward ciphertext.
    PeerBridgeOpened {
        request_id: Uuid,
        bridge_id: Uuid,
    },
    /// Opaque Noise_NK E2EE ciphertext frame forwarded across a Peer Bridge.
    PeerBridgeData {
        bridge_id: Uuid,
        payload_b64: String,
    },
    /// Either side closed the Peer Bridge stream cleanly or due to an upstream error.
    PeerBridgeClosed {
        bridge_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },

    /// Request a remote Orbit daemon to open a strictly allowlisted loopback preview tunnel
    /// targeting a running registered workspace service (HTTP/SSE/WebSocket HMR).
    PreviewTunnelOpen {
        request_id: Uuid,
        tunnel_id: Uuid,
        target_port: u16,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        proxy_host: Option<String>,
    },
    /// Daemon validated the target service port and opened the preview tunnel stream.
    PreviewTunnelOpened {
        request_id: Uuid,
        tunnel_id: Uuid,
        target_port: u16,
    },
    /// Raw stream bytes carried across an established preview tunnel over the existing E2EE session.
    PreviewTunnelData {
        tunnel_id: Uuid,
        payload_b64: String,
    },
    /// Either side closed the preview tunnel stream cleanly or due to an upstream error.
    PreviewTunnelClose {
        tunnel_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },

    /// Notify other sessions on the same account that Cloud Sync Vault state changed.
    NotifyFleetVaultChanged {
        request_id: Uuid,
        vault_fingerprint: String,
        revision: u64,
    },
    /// Daemon broadcast pushed to other connected clients when another device updates the vault.
    FleetVaultChanged {
        vault_fingerprint: String,
        revision: u64,
    },

    // 10-Role Zero-Config Task Routing & Hardened Verification / QA Subagent
    GetTaskRoutingPolicy {
        request_id: Uuid,
    },
    UpdateTaskRoutingPolicy {
        request_id: Uuid,
        policy: Box<TaskRoutingPolicy>,
    },
    ResolveTaskRoute {
        request_id: Uuid,
        prompt: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        explicit_role: Option<TaskRole>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        workspace_cwd: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_provider: Option<ProviderKind>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_account_slot_id: Option<String>,
    },
    TaskRoutingPolicySnapshot {
        request_id: Uuid,
        policy: Box<TaskRoutingPolicy>,
        effective_routes: Vec<EffectiveTaskRouteView>,
        ready_provider_count: usize,
        distinct_family_count: usize,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        recommended_source: Option<Box<RecommendedRoutingSourceInfo>>,
    },
    /// Fetch the latest recommended 10-role sub-agent routing manifest from Orbit's GitHub Raw
    /// catalog (or an explicit HTTPS manifest URL), persist it on the host, and apply it to
    /// automatic/non-customized roles (or reset custom overrides when `reset_custom_overrides` is true).
    RefreshRecommendedTaskRouting {
        request_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_url: Option<String>,
        #[serde(default)]
        reset_custom_overrides: bool,
    },
    /// Probe native CLIs, Hermes and optionally other ACP agents, their detected versions,
    /// and server-resolved safe update strategies.
    ListCliHarnesses {
        request_id: Uuid,
        #[serde(default)]
        include_acp: bool,
    },
    CliHarnessesSnapshot {
        request_id: Uuid,
        harnesses: Vec<CliHarnessStatus>,
    },
    /// One-click update one or more installed CLI harnesses on this host (empty `harness_ids`
    /// updates all installed updatable harnesses) and optionally force-refresh live model catalogs.
    UpdateCliHarnesses {
        request_id: Uuid,
        #[serde(default)]
        harness_ids: Vec<String>,
        #[serde(default)]
        include_acp: bool,
        #[serde(default = "wire_default_true")]
        refresh_models: bool,
    },
    CliHarnessesUpdated {
        request_id: Uuid,
        report: Box<CliHarnessUpdateReport>,
    },
    /// Re-scan installed coding CLIs, login-shell PATH, readiness, and ACP agents on this host
    /// without restarting the daemon, returning and broadcasting `HostCapabilitiesUpdated`.
    RefreshHostCapabilities {
        request_id: Uuid,
        #[serde(default)]
        force: bool,
    },
    /// Authoritative live host CLI availability & readiness snapshot (correlated reply when
    /// `request_id` is `Some`, or unsolicited broadcast to connected clients & mesh peers when `None`).
    HostCapabilitiesUpdated {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        request_id: Option<Uuid>,
        available_providers: Vec<ProviderKind>,
        #[serde(default)]
        readiness: Vec<ProviderReadinessInfo>,
        #[serde(default)]
        acp_installed_count: u32,
    },
    /// One-click install a supported coding CLI into Orbit's user-scoped tools directory
    /// (and optionally create a non-clobbering symlink/shim in `~/.local/bin` by default).
    InstallCliHarness {
        request_id: Uuid,
        harness_id: String,
        #[serde(default = "wire_default_true")]
        expose_in_local_bin: bool,
    },
    CliHarnessInstallStarted {
        request_id: Uuid,
        job_id: String,
        harness_id: String,
    },
    /// Streaming progress and completion broadcast for an active one-click CLI install job.
    CliHarnessInstallUpdated {
        job: Box<CliHarnessInstallJob>,
    },
    CancelCliHarnessInstall {
        request_id: Uuid,
        job_id: String,
    },
    /// Cleanly remove an Orbit-managed CLI installation from the user tools directory.
    UninstallCliHarness {
        request_id: Uuid,
        harness_id: String,
    },
    CliHarnessUninstalled {
        request_id: Uuid,
        harness_id: String,
        removed: bool,
    },
    TaskRouteResolved {
        request_id: Uuid,
        decision: Box<TaskRouteDecision>,
    },

    // Same-Harness Multi-Account Slots (<= 3 per provider) & Seamless Failover
    ListAccountSlots {
        request_id: Uuid,
    },
    AccountSlotsSnapshot {
        request_id: Option<Uuid>,
        slots: Vec<ProviderAccountSlot>,
        capabilities: Vec<ProviderMultiAccountCapability>,
        policy: AccountFailoverPolicy,
        active_failovers: Vec<ConversationFailoverState>,
    },
    CreateAccountSlot {
        request_id: Uuid,
        provider: ProviderKind,
        label: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        isolation_kind: Option<AccountIsolationKind>,
    },
    AccountSlotCreated {
        request_id: Uuid,
        slot: Box<ProviderAccountSlot>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        login_command: Option<String>,
        login_hint: String,
    },
    DeleteAccountSlot {
        request_id: Uuid,
        provider: ProviderKind,
        slot_id: String,
    },
    SetDefaultAccountSlot {
        request_id: Uuid,
        provider: ProviderKind,
        slot_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        migration_scope: Option<AccountSwitchMigrationScope>,
    },
    RenameAccountSlot {
        request_id: Uuid,
        provider: ProviderKind,
        slot_id: String,
        label: String,
    },
    SetAccountFailoverPolicy {
        request_id: Uuid,
        policy: AccountFailoverPolicy,
    },
    SwitchConversationAccount {
        request_id: Uuid,
        agent_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        target_slot_id: Option<String>,
        #[serde(default)]
        resume_partial_turn: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        timing: Option<AccountSwitchTiming>,
    },
    ConversationAccountSwitched {
        request_id: Uuid,
        agent_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        from_slot_id: Option<String>,
        to_slot_id: String,
        generation: u64,
        transfer_tier: String,
        #[serde(default)]
        deferred: bool,
        state: Box<ConversationFailoverState>,
    },
    ReconcileConversationFailover {
        request_id: Uuid,
        agent_id: String,
        action: FailoverReconcileAction,
    },
    ConversationFailoverUpdated {
        request_id: Option<Uuid>,
        state: Box<ConversationFailoverState>,
    },
    /// ACP uses `hermes:<provider>` to target a host-managed Hermes credential pool.
    StartAccountSlotLogin {
        request_id: Uuid,
        provider: ProviderKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        slot_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        label: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        isolation_kind: Option<AccountIsolationKind>,
        #[serde(default)]
        remote_mode: bool,
    },
    SubmitAccountSlotLoginCode {
        request_id: Uuid,
        session_id: String,
        code: String,
    },
    CancelAccountSlotLogin {
        request_id: Uuid,
        session_id: String,
    },
    AccountLoginSessionUpdated {
        request_id: Option<Uuid>,
        session: Box<AccountLoginSession>,
    },

    RpcError {
        request_id: Option<Uuid>,
        code: String,
        message: String,
    },
}

/// Binary PTY terminal stream frame (zero-JSON overhead for 120Hz mobile terminal rendering).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TerminalBinaryFrame {
    Output { slot: u8, data: Vec<u8> },
    Input { slot: u8, data: Vec<u8> },
    Resize { slot: u8, cols: u16, rows: u16 },
    Snapshot { slot: u8, data: Vec<u8> },
}

#[derive(Debug, thiserror::Error)]
pub enum ProtocolError {
    #[error("empty encrypted wire frame")]
    EmptyWireFrame,
    #[error("encrypted JSON wire frame exceeds size limit")]
    WireFrameTooLarge,
    #[error("unsupported encrypted wire frame type {0:#04x}")]
    UnsupportedWireFrame(u8),
    #[error("serialization error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("zstd compression error: {0}")]
    Compression(#[from] std::io::Error),
    #[error("malformed binary terminal frame")]
    InvalidBinaryFrame,
}

/// Anti-bomb upper bound on a single decompressed Zstd `WireMessage` payload (40 MiB,
/// accommodating up to 25 MiB base64-encoded media responses plus JSON envelope).
pub const MAX_ZSTD_WIRE_DECODE_BYTES: usize = 40 * 1024 * 1024;
/// WebSocket frame/message size cap shared across daemon, relay, client, and relay-transport
/// endpoints (48 MiB, safely carrying 25 MiB base64/E2EE frames without tearing down sessions).
pub const MAX_WS_FRAME_BYTES: usize = 48 * 1024 * 1024;
/// Target uncompressed JSON byte budget per paginated timeline batch (`TimelineCatchup` / `AgentRewound`).
pub const MAX_WIRE_TIMELINE_PAGE_BYTES: usize = 4 * 1024 * 1024;

/// Binary media chunk frame (zero-Base64, zero-JSON, zero-Zstd overhead for instant image loading
/// and HTTP Range progressive video/audio streaming over direct WebSockets and Noise E2EE).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MediaBinaryFrame {
    pub request_id: Uuid,
    pub offset_bytes: u64,
    pub total_size_bytes: u64,
    pub flags: u8,
    pub mime_type: String,
    pub etag: String,
    pub data: Vec<u8>,
}

pub const MEDIA_FRAME_FLAG_EOF: u8 = 0x01;
pub const MEDIA_FRAME_FLAG_ETAG_MISMATCH: u8 = 0x02;
/// Set when a `ReadMediaPreview` request served the untouched original file directly
/// (e.g. small image, SVG, animated GIF/WebP, or already-faststart low-bitrate video).
pub const MEDIA_FRAME_FLAG_PASSTHROUGH_ORIGINAL: u8 = 0x04;
pub const DEFAULT_MEDIA_RANGE_CHUNK_BYTES: u32 = 512 * 1024;
/// Low-latency streaming chunk size (256 KiB) tuned to minimize store-and-forward RTT over Relay.
pub const FAST_MEDIA_STREAM_CHUNK_BYTES: u32 = 256 * 1024;
pub const MAX_MEDIA_RANGE_CHUNK_BYTES: u32 = 1024 * 1024;
pub const MAX_MEDIA_STREAM_FILE_BYTES: u64 = 2 * 1024 * 1024 * 1024;

/// Client name identifying a dedicated background media streaming lane (`Hello.client_name`).
/// Daemons skip broadcast event subscriptions on media lanes so control traffic never contends.
pub const MEDIA_LANE_CLIENT_NAME: &str = "orbit-media-lane";

/// Discriminator byte prefix for raw binary media frames on direct WebSockets (`'M'`).
pub const DIRECT_BIN_MEDIA: u8 = 0x4D;

/// Discriminators in the authenticated plaintext of a Noise transport record.
pub const E2EE_FRAME_WIRE: u8 = 0x00;
pub const E2EE_FRAME_TERMINAL: u8 = 0x01;
pub const E2EE_FRAME_WIRE_JSON: u8 = 0x02;
pub const E2EE_FRAME_MEDIA: u8 = 0x03;

impl WireMessage {
    /// Returns the correlated RPC `request_id` when this message is a daemon-to-client
    /// terminal response (or correlated `RpcError`), or `None` for client requests,
    /// unsolicited broadcasts, and intermediate streaming chunks.
    ///
    /// Intentionally exhaustive (no `_ => None` wildcard) so every future [`WireMessage`]
    /// variant must be explicitly categorized at compile time.
    #[must_use]
    pub fn response_request_id(&self) -> Option<Uuid> {
        match self {
            Self::ProjectMemoriesList { request_id, .. }
            | Self::ProjectMemorySaved { request_id, .. }
            | Self::ProjectMemoryDeleted { request_id, .. }
            | Self::ProjectMemoryRecallResult { request_id, .. }
            | Self::VoiceConfigState { request_id, .. }
            | Self::VoiceTranscriptionResult { request_id, .. }
            | Self::VoicePermissionResult { request_id, .. }
            | Self::VoiceSpeechResult { request_id, .. }
            | Self::DiscoveredProjectsSnapshot { request_id, .. }
            | Self::DirectoryEntriesResponse { request_id, .. }
            | Self::ModelsSnapshot { request_id, .. }
            | Self::WorkspacesSnapshot { request_id, .. }
            | Self::WorkspaceCreated { request_id, .. }
            | Self::WorkspaceScriptsSnapshot { request_id, .. }
            | Self::GitStatusResponse { request_id, .. }
            | Self::GitReposResponse { request_id, .. }
            | Self::GitDiffResponse { request_id, .. }
            | Self::GitMutationResult { request_id, .. }
            | Self::GitBranchCheckedOut { request_id, .. }
            | Self::GitCollabResponse { request_id, .. }
            | Self::WorkspaceFilesResponse { request_id, .. }
            | Self::WorkspaceSymbolsResponse { request_id, .. }
            | Self::SearchMessagesResult { request_id, .. }
            | Self::WorkspaceFileWritten { request_id, .. }
            | Self::WorkspaceEntryMutated { request_id, .. }
            | Self::AgentsSnapshot { request_id, .. }
            | Self::AgentCreated { request_id, .. }
            | Self::AgentForked { request_id, .. }
            | Self::PendingPermissionsSnapshot { request_id, .. }
            | Self::RewindPreviewResult { request_id, .. }
            | Self::PersonalAgentActivitySnapshot { request_id, .. }
            | Self::Ack { request_id }
            | Self::TimelineCatchup { request_id, .. }
            | Self::TimelineHistoryPage { request_id, .. }
            | Self::HostRelayConfigured { request_id, .. }
            | Self::TerminalsSnapshot { request_id, .. }
            | Self::TerminalAttached { request_id, .. }
            | Self::TerminalCaptured { request_id, .. }
            | Self::ProfilesSnapshot { request_id, .. }
            | Self::ProfileUpserted { request_id, .. }
            | Self::SchedulesSnapshot { request_id, .. }
            | Self::ScheduleCreated { request_id, .. }
            | Self::ScheduleRunsSnapshot { request_id, .. }
            | Self::ConnectedHostsSnapshot { request_id, .. }
            | Self::ConnectedHostAdded { request_id, .. }
            | Self::MeshScopeMigrated { request_id, .. }
            | Self::MeshTokenIssued { request_id, .. }
            | Self::MeshTokensSnapshot { request_id, .. }
            | Self::OrchestrationConfigSnapshot { request_id, .. }
            | Self::PersonalRouterStatusSnapshot { request_id, .. }
            | Self::RouterCapabilitiesResponse { request_id, .. }
            | Self::FleetRouterHostsSnapshot { request_id, .. }
            | Self::HermesBridgeConfigResponse { request_id, .. }
            | Self::ProjectContextResponse { request_id, .. }
            | Self::OrchestrationSkillsSnapshot { request_id, .. }
            | Self::ManagedSkillsSnapshot { request_id, .. }
            | Self::ManagedSkillContentResponse { request_id, .. }
            | Self::KeepAwakeStatusSnapshot { request_id, .. }
            | Self::ProviderSubagentsSnapshot { request_id, .. }
            | Self::ProviderSubagentTimelineCatchup { request_id, .. }
            | Self::ProviderModelsSnapshot { request_id, .. }
            | Self::AttachmentStaged { request_id, .. }
            | Self::SideSessionWarmed { request_id, .. }
            | Self::SideQuestionThreadLoaded { request_id, .. }
            | Self::SideQuestionDone { request_id, .. }
            | Self::HostSyncStateSnapshot { request_id, .. }
            | Self::WorkspaceBoardSnapshot { request_id, .. }
            | Self::WorkspaceEventsSnapshot { request_id, .. }
            | Self::ConversationHarvested { request_id, .. }
            | Self::AcpAgentsSnapshot { request_id, .. }
            | Self::AcpAgentProbeResult { request_id, .. }
            | Self::WorktreeHandoffPreviewResult { request_id, .. }
            | Self::WorktreeHandoffExecuted { request_id, .. }
            | Self::ArtifactsSnapshot { request_id, .. }
            | Self::ArtifactContent { request_id, .. }
            | Self::McpResourceResponse { request_id, .. }
            | Self::ArtifactMcpToolResponse { request_id, .. }
            | Self::InstructionFilesSnapshot { request_id, .. }
            | Self::InstructionFileContentResponse { request_id, .. }
            | Self::InstructionFileSavedResponse { request_id, .. }
            | Self::ExternalMcpServersSnapshot { request_id, .. }
            | Self::ExternalMcpProbeResponse { request_id, .. }
            | Self::PathRulesSnapshot { request_id, .. }
            | Self::MatchedPathRulesResponse { request_id, .. }
            | Self::PluginsList { request_id, .. }
            | Self::PluginInstalled { request_id, .. }
            | Self::PluginOpResult { request_id, .. }
            | Self::PluginUiRendered { request_id, .. }
            | Self::LspServersSnapshot { request_id, .. }
            | Self::LspSymbolsResponse { request_id, .. }
            | Self::LspDiagnosticsResponse { request_id, .. }
            | Self::LspLocationsResponse { request_id, .. }
            | Self::LspHoverResponse { request_id, .. }
            | Self::LspReferencesResponse { request_id, .. }
            | Self::LspCompletionResponse { request_id, .. }
            | Self::LspCodeActionResponse { request_id, .. }
            | Self::LspWorkspaceEditResponse { request_id, .. }
            | Self::SandboxConfig { request_id, .. }
            | Self::AuditChainStatus { request_id, .. }
            | Self::AuditChainExport { request_id, .. }
            | Self::DiagnosticBundleReady { request_id, .. }
            | Self::ExternalIdeMigrationResult { request_id, .. }
            | Self::SessionUsageResponse { request_id, .. }
            | Self::UsageInsightsResponse { request_id, .. }
            | Self::ContextOccupancyResponse { request_id, .. }
            | Self::SessionTelemetryResponse { request_id, .. }
            | Self::ControlOperationStatus { request_id, .. }
            | Self::LifecycleHooksSnapshot { request_id, .. }
            | Self::HookTestResultResponse { request_id, .. }
            | Self::ConditionalTimerCreated { request_id, .. }
            | Self::ConditionalTimersSnapshot { request_id, .. }
            | Self::ConditionalTimerUpdated { request_id, .. }
            | Self::FimConfigState { request_id, .. }
            | Self::InlineEditPrediction { request_id, .. }
            | Self::PrPatrolCompleted { request_id, .. }
            | Self::GuardianConfigSnapshot { request_id, .. }
            | Self::PermissionRulesSnapshot { request_id, .. }
            | Self::PermissionRuleUpdated { request_id, .. }
            | Self::PermissionRuleDeleted { request_id, .. }
            | Self::PermissionsBatchResolved { request_id, .. }
            | Self::GoalRunUpdated { request_id, .. }
            | Self::GoalRunsSnapshot { request_id, .. }
            | Self::MonitorWatchUpdated { request_id, .. }
            | Self::MonitorWatchesSnapshot { request_id, .. }
            | Self::EventTriggersSnapshot { request_id, .. }
            | Self::EventTriggerTestResponse { request_id, .. }
            | Self::BrowserSessionsSnapshot { request_id, .. }
            | Self::BrowserSessionUpdated { request_id, .. }
            | Self::BrowserActionResponse { request_id, .. }
            | Self::WorkflowRunUpdated { request_id, .. }
            | Self::WorkflowRunsSnapshot { request_id, .. }
            | Self::ImChannelsSnapshot { request_id, .. }
            | Self::ImChannelTestResponse { request_id, .. }
            | Self::PushDevicesSnapshot { request_id, .. }
            | Self::PushTestResponse { request_id, .. }
            | Self::PeerBridgeOpened { request_id, .. }
            | Self::PreviewTunnelOpened { request_id, .. }
            | Self::TaskRoutingPolicySnapshot { request_id, .. }
            | Self::CliHarnessesSnapshot { request_id, .. }
            | Self::CliHarnessesUpdated { request_id, .. }
            | Self::CliHarnessInstallStarted { request_id, .. }
            | Self::CliHarnessUninstalled { request_id, .. }
            | Self::TaskRouteResolved { request_id, .. }
            | Self::AccountSlotCreated { request_id, .. }
            | Self::ConversationAccountSwitched { request_id, .. } => Some(*request_id),

            Self::WorkspaceFileContentResponse(payload) => Some(payload.request_id),

            Self::SideQuestionEvent {
                request_id, event, ..
            } => matches!(event.as_ref(), SideQuestionEventPayload::Done { .. })
                .then_some(*request_id),

            Self::AgentRewound { request_id, .. }
            | Self::QuotaReport { request_id, .. }
            | Self::ArtifactUpdated { request_id, .. }
            | Self::ArtifactDeleted { request_id, .. }
            | Self::AccountSlotsSnapshot { request_id, .. }
            | Self::ConversationFailoverUpdated { request_id, .. }
            | Self::AccountLoginSessionUpdated { request_id, .. }
            | Self::HostCapabilitiesUpdated { request_id, .. }
            | Self::RpcError { request_id, .. } => *request_id,

            Self::Hello { .. }
            | Self::Welcome { .. }
            | Self::Ping { .. }
            | Self::Pong { .. }
            | Self::ListProjectMemories { .. }
            | Self::UpsertProjectMemory(..)
            | Self::ConfirmProjectMemory { .. }
            | Self::DeleteProjectMemory { .. }
            | Self::RecallProjectMemories { .. }
            | Self::GetVoiceConfig { .. }
            | Self::UpdateVoiceConfig { .. }
            | Self::DownloadVoiceModel { .. }
            | Self::DeleteVoiceModel { .. }
            | Self::TranscribeVoiceAudio { .. }
            | Self::ParseVoiceTranscript { .. }
            | Self::ApproveVoicePermission { .. }
            | Self::SynthesizeVoiceSpeech { .. }
            | Self::DiscoverProjects { .. }
            | Self::ListDirectory { .. }
            | Self::ListModels { .. }
            | Self::ListWorkspaces { .. }
            | Self::CreateWorkspace(..)
            | Self::WorkspaceUpdated { .. }
            | Self::WorkspaceFilesChanged { .. }
            | Self::WorkspaceSetupProgress { .. }
            | Self::RenameWorkspace { .. }
            | Self::ArchiveWorkspace { .. }
            | Self::UnarchiveWorkspace { .. }
            | Self::ListWorkspaceScripts { .. }
            | Self::StartWorkspaceScript { .. }
            | Self::StopWorkspaceScript { .. }
            | Self::WorkspaceScriptUpdated { .. }
            | Self::GetGitStatus { .. }
            | Self::InspectGitRepos { .. }
            | Self::GetGitDiff { .. }
            | Self::GitStageFiles { .. }
            | Self::GitUnstageFiles { .. }
            | Self::GitApplyHunk { .. }
            | Self::GitDiscardFiles { .. }
            | Self::GitCommit { .. }
            | Self::GitPush { .. }
            | Self::GitCreatePr { .. }
            | Self::GitStashList { .. }
            | Self::GitStashPush { .. }
            | Self::GitStashApply { .. }
            | Self::GitStashPop { .. }
            | Self::GitStashDrop { .. }
            | Self::GitRebaseStatus { .. }
            | Self::GitRebaseStart { .. }
            | Self::GitRebaseContinue { .. }
            | Self::GitRebaseAbort { .. }
            | Self::GitRebaseSkip { .. }
            | Self::GitListConflicts { .. }
            | Self::GitResolveConflict { .. }
            | Self::GitPrStatus { .. }
            | Self::GitGenerateCommitMessage { .. }
            | Self::GitListBranches { .. }
            | Self::GitCheckoutBranch { .. }
            | Self::ListWorkspaceFiles { .. }
            | Self::SearchWorkspaceSymbols { .. }
            | Self::SearchMessages { .. }
            | Self::ReadWorkspaceFile { .. }
            | Self::ReadMediaRange { .. }
            | Self::ReadMediaPreview(..)
            | Self::CancelMediaStream { .. }
            | Self::WriteWorkspaceFile { .. }
            | Self::CreateWorkspaceEntry { .. }
            | Self::RenameWorkspaceEntry { .. }
            | Self::DeleteWorkspaceEntry { .. }
            | Self::ListAgents { .. }
            | Self::CreateAgent(..)
            | Self::ForkAgent(..)
            | Self::AgentUpdated { .. }
            | Self::AgentDeleted { .. }
            | Self::SendPrompt(..)
            | Self::EnqueuePrompt { .. }
            | Self::RemoveQueuedPrompt { .. }
            | Self::FlushQueuedPromptNow { .. }
            | Self::ReorderQueuedPrompts { .. }
            | Self::UpgradeDaemon { .. }
            | Self::InterruptTurn { .. }
            | Self::RestartAgentRuntime { .. }
            | Self::SetSessionMode { .. }
            | Self::SetAgentConfig { .. }
            | Self::SetAgentModel { .. }
            | Self::SwitchAgentProvider { .. }
            | Self::ArchiveAgent { .. }
            | Self::UnarchiveAgent { .. }
            | Self::KillAgent { .. }
            | Self::DeleteAgent { .. }
            | Self::DetachAgent { .. }
            | Self::MarkAgentRead { .. }
            | Self::MarkAgentUnread { .. }
            | Self::SetAgentPinned { .. }
            | Self::UpdateAgent(..)
            | Self::ListPendingPermissions { .. }
            | Self::PreviewRewindAgent { .. }
            | Self::RewindAgent { .. }
            | Self::ResolvePermission { .. }
            | Self::RecommendPermission { .. }
            | Self::ListPersonalAgentActivity { .. }
            | Self::ResolvePlanApproval { .. }
            | Self::AnswerQuestion { .. }
            | Self::SubscribeTimeline { .. }
            | Self::FetchTimelineBefore { .. }
            | Self::TimelineLive { .. }
            | Self::ConfigureHostRelay { .. }
            | Self::ListTerminals { .. }
            | Self::CreateTerminal { .. }
            | Self::AttachTerminal { .. }
            | Self::KillTerminal { .. }
            | Self::CaptureTerminal { .. }
            | Self::SendTerminalKeys { .. }
            | Self::ListProfiles { .. }
            | Self::UpsertProfile { .. }
            | Self::DeleteProfile { .. }
            | Self::ListSchedules { .. }
            | Self::CreateSchedule(..)
            | Self::ScheduleUpdated { .. }
            | Self::ScheduleDeleted { .. }
            | Self::UpdateSchedule(..)
            | Self::PauseSchedule { .. }
            | Self::ResumeSchedule { .. }
            | Self::RunScheduleOnce { .. }
            | Self::DeleteSchedule { .. }
            | Self::ListScheduleRuns { .. }
            | Self::ListConnectedHosts { .. }
            | Self::AddConnectedHost { .. }
            | Self::ConnectedHostUpdated { .. }
            | Self::ConnectedHostRemoved { .. }
            | Self::UpdateConnectedHost { .. }
            | Self::RemoveConnectedHost { .. }
            | Self::SyncMeshMembers { .. }
            | Self::MigrateMeshScope { .. }
            | Self::IssueMeshToken { .. }
            | Self::ListMeshTokens { .. }
            | Self::RevokeMeshToken { .. }
            | Self::GetOrchestrationConfig { .. }
            | Self::UpdateOrchestrationConfig { .. }
            | Self::SetAccountDefaultMode { .. }
            | Self::GetPersonalRouterStatus { .. }
            | Self::ConfigurePersonalRouter { .. }
            | Self::ProbeRouterCapabilities { .. }
            | Self::DiscoverFleetRouterHosts { .. }
            | Self::ExportHermesBridgeConfig { .. }
            | Self::InspectProjectContext { .. }
            | Self::ListOrchestrationSkills { .. }
            | Self::SyncOrchestrationSkills { .. }
            | Self::ListManagedSkills { .. }
            | Self::ReadManagedSkill { .. }
            | Self::UpsertManagedSkill(..)
            | Self::ToggleManagedSkill { .. }
            | Self::DeleteManagedSkill { .. }
            | Self::ImportManagedSkill { .. }
            | Self::GetKeepAwakeStatus { .. }
            | Self::KeepAwakeStatusUpdated { .. }
            | Self::ListProviderSubagents { .. }
            | Self::ProviderSubagentUpdated { .. }
            | Self::SubscribeProviderSubagent { .. }
            | Self::ProviderSubagentTimelineLive { .. }
            | Self::RefreshQuotas { .. }
            | Self::ListProviderModels { .. }
            | Self::StageAttachmentChunk { .. }
            | Self::AskSideQuestion(..)
            | Self::WarmSideSession { .. }
            | Self::CancelSideQuestion { .. }
            | Self::GetSideQuestionThread { .. }
            | Self::ResetSideQuestionThread { .. }
            | Self::PromoteSideQuestionToSession { .. }
            | Self::SideQuestionDelta { .. }
            | Self::GetHostSyncState { .. }
            | Self::HostSyncStateUpdated { .. }
            | Self::UpsertHostProject { .. }
            | Self::DeleteHostProject { .. }
            | Self::SetHostProjectOrder { .. }
            | Self::MergeHostClientUiPrefs { .. }
            | Self::ReorderPinnedAgents { .. }
            | Self::SyncComposerDraft { .. }
            | Self::ListComposerDrafts
            | Self::ComposerDraftUpdated { .. }
            | Self::ComposerDraftsSnapshot { .. }
            | Self::GetWorkspaceBoard { .. }
            | Self::UpdateWorkspaceBoard { .. }
            | Self::WorkspaceBoardUpdated { .. }
            | Self::ListWorkspaceEvents { .. }
            | Self::WorkspaceEventRecorded { .. }
            | Self::UpdateWorkspaceGoal { .. }
            | Self::ResetWorkspaceBoard { .. }
            | Self::ResolveWorkspaceConflict { .. }
            | Self::HarvestConversation { .. }
            | Self::MoveAgentToWorkspace { .. }
            | Self::MergeWorkspaces { .. }
            | Self::DismissClusterSuggestion { .. }
            | Self::OrganizeProjectWorkspaces { .. }
            | Self::SummarizeAgent { .. }
            | Self::WorkspaceOrganizeProgress { .. }
            | Self::ListAcpAgents { .. }
            | Self::UpsertCustomAcpAgent { .. }
            | Self::DeleteCustomAcpAgent { .. }
            | Self::TestAcpAgent { .. }
            | Self::RefreshAcpRegistry { .. }
            | Self::PreviewWorktreeHandoff { .. }
            | Self::ExecuteWorktreeHandoff { .. }
            | Self::ListArtifacts { .. }
            | Self::GetArtifact { .. }
            | Self::UpsertArtifact(..)
            | Self::DeleteArtifact { .. }
            | Self::ReadMcpResource { .. }
            | Self::CallArtifactMcpTool { .. }
            | Self::ListInstructionFiles { .. }
            | Self::ReadInstructionFile { .. }
            | Self::SaveInstructionFile { .. }
            | Self::ListExternalMcpServers { .. }
            | Self::UpsertExternalMcpServer { .. }
            | Self::ToggleExternalMcpServer { .. }
            | Self::DeleteExternalMcpServer { .. }
            | Self::ProbeExternalMcpServer { .. }
            | Self::ListPathRules { .. }
            | Self::UpsertPathRule(..)
            | Self::DeletePathRule { .. }
            | Self::MatchPathRules { .. }
            | Self::ListPlugins { .. }
            | Self::InstallPlugin { .. }
            | Self::SetPluginEnabled { .. }
            | Self::UninstallPlugin { .. }
            | Self::InvokePluginOp { .. }
            | Self::RenderPluginUi { .. }
            | Self::ListLspServers { .. }
            | Self::LspQuerySymbols { .. }
            | Self::LspGetDiagnostics { .. }
            | Self::LspGotoDefinition { .. }
            | Self::LspHover { .. }
            | Self::LspReferences { .. }
            | Self::LspCompletion { .. }
            | Self::LspCodeActionRequest { .. }
            | Self::LspRename { .. }
            | Self::LspApplyWorkspaceEdit { .. }
            | Self::RestartLspServer { .. }
            | Self::GetSandboxConfig { .. }
            | Self::UpdateSandboxConfig { .. }
            | Self::GetAuditChainStatus { .. }
            | Self::ExportAuditChain { .. }
            | Self::ExportDiagnosticBundle { .. }
            | Self::CompactAgentContext { .. }
            | Self::InspectExternalIdeMigration { .. }
            | Self::ExecuteExternalIdeMigration { .. }
            | Self::GetSessionUsage { .. }
            | Self::GetUsageInsights { .. }
            | Self::GetContextOccupancy { .. }
            | Self::GetSessionTelemetry { .. }
            | Self::SessionTelemetryUpdated { .. }
            | Self::GetControlOperationStatus { .. }
            | Self::ListLifecycleHooks { .. }
            | Self::UpsertLifecycleHook { .. }
            | Self::DeleteLifecycleHook { .. }
            | Self::SetProjectHooksTrust { .. }
            | Self::TestLifecycleHook { .. }
            | Self::CreateConditionalTimer { .. }
            | Self::ListConditionalTimers { .. }
            | Self::CancelConditionalTimer { .. }
            | Self::FireConditionalTimerNow { .. }
            | Self::ConditionalTimerEvent { .. }
            | Self::GetFimConfig { .. }
            | Self::UpdateFimConfig { .. }
            | Self::PredictInlineEdit { .. }
            | Self::RunPrPatrol { .. }
            | Self::GetGuardianConfig { .. }
            | Self::UpdateGuardianConfig { .. }
            | Self::ListPermissionRules { .. }
            | Self::UpsertPermissionRule { .. }
            | Self::DeletePermissionRule { .. }
            | Self::ResolvePermissionsBatch { .. }
            | Self::StartGoalRun { .. }
            | Self::ListGoalRuns { .. }
            | Self::ControlGoalRun { .. }
            | Self::UpdateGoalRun { .. }
            | Self::GoalRunEvent { .. }
            | Self::StartMonitorWatch { .. }
            | Self::ListMonitorWatches { .. }
            | Self::StopMonitorWatch { .. }
            | Self::MonitorWatchEvent { .. }
            | Self::ListEventTriggers { .. }
            | Self::UpsertEventTrigger(..)
            | Self::DeleteEventTrigger { .. }
            | Self::TestEventTrigger { .. }
            | Self::ListBrowserSessions { .. }
            | Self::CreateBrowserSession { .. }
            | Self::ExecuteBrowserAction { .. }
            | Self::CloseBrowserSession { .. }
            | Self::UpdateBrowserPolicy { .. }
            | Self::StartBatchFanout(..)
            | Self::StartDagWorkflow { .. }
            | Self::StartBestOfN(..)
            | Self::ListWorkflowRuns { .. }
            | Self::CancelWorkflowRun { .. }
            | Self::SelectBestOfNWinner { .. }
            | Self::WorkflowRunEvent { .. }
            | Self::ListImChannels { .. }
            | Self::UpsertImChannel(..)
            | Self::DeleteImChannel { .. }
            | Self::TestImChannel { .. }
            | Self::RegisterPushDevice { .. }
            | Self::RegisterLiveActivityToken { .. }
            | Self::UnregisterPushDevice { .. }
            | Self::ListPushDevices { .. }
            | Self::UpdatePushPreferences { .. }
            | Self::TestPushNotification { .. }
            | Self::PeerBridgeOpen { .. }
            | Self::PeerBridgeData { .. }
            | Self::PeerBridgeClosed { .. }
            | Self::PreviewTunnelOpen { .. }
            | Self::PreviewTunnelData { .. }
            | Self::PreviewTunnelClose { .. }
            | Self::NotifyFleetVaultChanged { .. }
            | Self::FleetVaultChanged { .. }
            | Self::GetTaskRoutingPolicy { .. }
            | Self::UpdateTaskRoutingPolicy { .. }
            | Self::RefreshRecommendedTaskRouting { .. }
            | Self::ListCliHarnesses { .. }
            | Self::UpdateCliHarnesses { .. }
            | Self::RefreshHostCapabilities { .. }
            | Self::InstallCliHarness { .. }
            | Self::CliHarnessInstallUpdated { .. }
            | Self::CancelCliHarnessInstall { .. }
            | Self::UninstallCliHarness { .. }
            | Self::ResolveTaskRoute { .. }
            | Self::ListAccountSlots { .. }
            | Self::CreateAccountSlot { .. }
            | Self::DeleteAccountSlot { .. }
            | Self::SetDefaultAccountSlot { .. }
            | Self::RenameAccountSlot { .. }
            | Self::SetAccountFailoverPolicy { .. }
            | Self::SwitchConversationAccount { .. }
            | Self::ReconcileConversationFailover { .. }
            | Self::StartAccountSlotLogin { .. }
            | Self::SubmitAccountSlotLoginCode { .. }
            | Self::CancelAccountSlotLogin { .. } => None,
        }
    }

    /// Single-monomorphization JSON writer (`#[inline(never)]`) so downstream crates do not
    /// duplicate `WireMessage::serialize` across every crate and codegen unit.
    #[inline(never)]
    fn write_json_to_vec(&self, buf: &mut Vec<u8>) -> Result<(), serde_json::Error> {
        serde_json::to_writer(buf, self)
    }

    /// Single-monomorphization JSON byte encoder (`#[inline(never)]`) so downstream crates do not
    /// duplicate `WireMessage::serialize` across every crate and codegen unit.
    #[inline(never)]
    pub fn to_json_vec(&self) -> Result<Vec<u8>, serde_json::Error> {
        let mut buf = Vec::with_capacity(128);
        self.write_json_to_vec(&mut buf)?;
        Ok(buf)
    }

    /// Single-monomorphization JSON string encoder built on [`Self::to_json_vec`].
    #[inline(never)]
    pub fn to_json_string(&self) -> Result<String, serde_json::Error> {
        let bytes = self.to_json_vec()?;
        String::from_utf8(bytes)
            .map_err(|e| serde::ser::Error::custom(format!("non-utf8 wire JSON output: {e}")))
    }

    /// Single-monomorphization JSON byte decoder (`#[inline(never)]`) so downstream crates do not
    /// duplicate `WireMessage::deserialize` across every crate and codegen unit.
    #[inline(never)]
    pub fn from_json_slice(bytes: &[u8]) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(bytes)
    }

    /// Single-monomorphization JSON string decoder built on [`Self::from_json_slice`].
    #[inline(never)]
    pub fn from_json_str(raw: &str) -> Result<Self, serde_json::Error> {
        Self::from_json_slice(raw.as_bytes())
    }

    pub fn encode_e2ee(&self, compressed: bool) -> Result<Vec<u8>, ProtocolError> {
        if compressed {
            #[cfg(all(feature = "zstd-compression", not(target_arch = "wasm32")))]
            {
                return zstd_codec::encode_e2ee_auto(self);
            }
            #[cfg(not(all(feature = "zstd-compression", not(target_arch = "wasm32"))))]
            return Err(ProtocolError::UnsupportedWireFrame(E2EE_FRAME_WIRE));
        }
        let mut frame = Vec::with_capacity(128);
        frame.push(E2EE_FRAME_WIRE_JSON);
        self.write_json_to_vec(&mut frame)?;
        Ok(frame)
    }

    pub fn decode_e2ee(frame: &[u8]) -> Result<Self, ProtocolError> {
        let (&kind, body) = frame.split_first().ok_or(ProtocolError::EmptyWireFrame)?;
        match kind {
            E2EE_FRAME_WIRE_JSON if body.len() <= MAX_ZSTD_WIRE_DECODE_BYTES => {
                Ok(Self::from_json_slice(body)?)
            }
            E2EE_FRAME_WIRE_JSON => Err(ProtocolError::WireFrameTooLarge),
            #[cfg(all(feature = "zstd-compression", not(target_arch = "wasm32")))]
            E2EE_FRAME_WIRE => Self::decode_zstd(body),
            _ => Err(ProtocolError::UnsupportedWireFrame(kind)),
        }
    }

    /// Encode message as Zstd-compressed JSON bytes for cross-border / mobile bandwidth efficiency.
    #[cfg(all(feature = "zstd-compression", not(target_arch = "wasm32")))]
    pub fn encode_zstd(&self, level: i32) -> Result<Vec<u8>, ProtocolError> {
        zstd_codec::encode_wire_message(self, level, None)
    }

    /// Encode message as Zstd-compressed JSON bytes prefixed with a 1-byte wire tag in-place
    /// (zero secondary buffer allocation or `memcpy`).
    #[cfg(all(feature = "zstd-compression", not(target_arch = "wasm32")))]
    pub fn encode_zstd_prefixed(&self, level: i32, prefix: u8) -> Result<Vec<u8>, ProtocolError> {
        zstd_codec::encode_wire_message(self, level, Some(prefix))
    }

    /// Decode a Zstd-compressed WireMessage (with a 40 MiB anti-bomb cap).
    #[cfg(all(feature = "zstd-compression", not(target_arch = "wasm32")))]
    pub fn decode_zstd(compressed: &[u8]) -> Result<Self, ProtocolError> {
        zstd_codec::decode_wire_message(compressed)
    }

    /// Decompress a Zstd-compressed wire JSON payload into raw UTF-8/bytes with the same
    /// 40 MiB anti-bomb cap (used for error correlation when deserialization fails).
    #[cfg(all(feature = "zstd-compression", not(target_arch = "wasm32")))]
    pub fn decompress_zstd_raw(compressed: &[u8]) -> Result<Vec<u8>, ProtocolError> {
        zstd_codec::decompress_wire_raw(compressed)
    }
}

#[cfg(all(feature = "zstd-compression", not(target_arch = "wasm32")))]
mod zstd_codec {
    use std::cell::RefCell;
    use std::io;

    use zstd::stream::raw::{Decoder, InBuffer, Operation, OutBuffer};

    use super::{MAX_ZSTD_WIRE_DECODE_BYTES, ProtocolError, WireMessage};

    /// Cap retained thread-local scratch capacity so rare multi-megabyte bursts never pin RAM.
    const MAX_RETAINED_SCRATCH_BYTES: usize = 256 * 1024;
    const MIN_DECODE_STEP_BYTES: usize = 4 * 1024;
    const MAX_DECODE_STEP_BYTES: usize = 256 * 1024;

    struct ThreadLocalZstd {
        compressor: Option<(i32, zstd::bulk::Compressor<'static>)>,
        decoder: Option<Decoder<'static>>,
        encode_scratch: Vec<u8>,
        decode_scratch: Vec<u8>,
    }

    impl ThreadLocalZstd {
        fn new() -> Self {
            Self {
                compressor: None,
                decoder: None,
                encode_scratch: Vec::new(),
                decode_scratch: Vec::new(),
            }
        }

        fn compress_with_slot(
            compressor: &mut Option<(i32, zstd::bulk::Compressor<'static>)>,
            src: &[u8],
            level: i32,
            prefix: Option<u8>,
        ) -> Result<Vec<u8>, ProtocolError> {
            let comp = match compressor {
                Some((cached_level, comp)) => {
                    if *cached_level != level {
                        comp.set_compression_level(level)?;
                        *cached_level = level;
                    }
                    comp
                }
                None => {
                    let comp = zstd::bulk::Compressor::new(level)?;
                    &mut compressor.insert((level, comp)).1
                }
            };
            match prefix {
                None => Ok(comp.compress(src)?),
                Some(tag) => {
                    let bound = zstd::zstd_safe::compress_bound(src.len());
                    let mut frame = Vec::with_capacity(1usize.saturating_add(bound));
                    frame.push(tag);
                    let mut cursor = io::Cursor::new(frame);
                    cursor.set_position(1);
                    comp.compress_to_buffer(src, &mut cursor)?;
                    Ok(cursor.into_inner())
                }
            }
        }

        fn decompress_into_scratch(&mut self, compressed: &[u8]) -> Result<(), ProtocolError> {
            self.decode_scratch.clear();
            if compressed.is_empty() {
                return Ok(());
            }
            let decoder = match self.decoder {
                Some(ref mut dec) => {
                    dec.reinit()?;
                    dec
                }
                None => {
                    let dec = Decoder::new()?;
                    self.decoder.insert(dec)
                }
            };

            let max_allowed = MAX_ZSTD_WIRE_DECODE_BYTES;
            let hard_cap = max_allowed + 1;
            let mut in_pos = 0usize;
            let mut last_hint = 0usize;

            while in_pos < compressed.len() || last_hint > 0 {
                let remaining_budget = hard_cap.saturating_sub(self.decode_scratch.len());
                if remaining_budget == 0 {
                    return Err(payload_too_large_error());
                }

                let prev_len = self.decode_scratch.len();
                if self.decode_scratch.capacity() == prev_len {
                    let guess = if prev_len == 0 {
                        compressed.len().saturating_mul(4)
                    } else {
                        prev_len
                    };
                    let step = remaining_budget
                        .min(guess.clamp(MIN_DECODE_STEP_BYTES, MAX_DECODE_STEP_BYTES));
                    self.decode_scratch.reserve_exact(step);
                }

                let mut in_buf = InBuffer::around(&compressed[in_pos..]);
                let hint = if self.decode_scratch.capacity() <= hard_cap {
                    let mut out_buf = OutBuffer::around_pos(&mut self.decode_scratch, prev_len);
                    decoder.run(&mut in_buf, &mut out_buf)?
                } else {
                    // Guard against allocator over-allocation right at the anti-bomb boundary.
                    let mut tail = [0u8; MIN_DECODE_STEP_BYTES];
                    let take = remaining_budget.min(tail.len());
                    let mut out_buf = OutBuffer::around(&mut tail[..take]);
                    let h = decoder.run(&mut in_buf, &mut out_buf)?;
                    let written = out_buf.pos();
                    self.decode_scratch.extend_from_slice(&tail[..written]);
                    h
                };

                let consumed = in_buf.pos;
                in_pos += consumed;
                let produced = self.decode_scratch.len() - prev_len;
                last_hint = hint;

                if self.decode_scratch.len() > max_allowed {
                    return Err(payload_too_large_error());
                }
                if hint == 0 {
                    if in_pos >= compressed.len() {
                        break;
                    }
                } else if consumed == 0 && produced == 0 {
                    return Err(ProtocolError::Compression(io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "truncated zstd wire frame",
                    )));
                }
            }
            Ok(())
        }
    }

    fn payload_too_large_error() -> ProtocolError {
        ProtocolError::Compression(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "zstd wire payload exceeds {} MiB limit",
                MAX_ZSTD_WIRE_DECODE_BYTES / (1024 * 1024)
            ),
        ))
    }

    fn trim_scratch(buf: &mut Vec<u8>) {
        buf.clear();
        if buf.capacity() > MAX_RETAINED_SCRATCH_BYTES {
            buf.shrink_to(MAX_RETAINED_SCRATCH_BYTES);
        }
    }

    thread_local! {
        static ZSTD_TLS: RefCell<ThreadLocalZstd> = RefCell::new(ThreadLocalZstd::new());
    }

    /// Tiny control frames (`Ping`, `Pong`, `MarkAgentRead`, `SubscribeTimeline`, etc.) below 192B
    /// skip Zstd `CCtx` framing/header overhead (which expands <120B payloads) and emit raw
    /// `E2EE_FRAME_WIRE_JSON` (`0x02`), decoded universally by every `WireMessage::decode_e2ee`.
    const SMALL_E2EE_RAW_JSON_MAX_BYTES: usize = 192;

    pub(super) fn encode_e2ee_auto(msg: &WireMessage) -> Result<Vec<u8>, ProtocolError> {
        ZSTD_TLS.with(|cell| {
            if let Ok(mut tls) = cell.try_borrow_mut() {
                tls.encode_scratch.clear();
                let write_res = msg.write_json_to_vec(&mut tls.encode_scratch);
                if let Err(err) = write_res {
                    trim_scratch(&mut tls.encode_scratch);
                    return Err(err.into());
                }
                if tls.encode_scratch.len() < SMALL_E2EE_RAW_JSON_MAX_BYTES {
                    let mut out = Vec::with_capacity(1 + tls.encode_scratch.len());
                    out.push(super::E2EE_FRAME_WIRE_JSON);
                    out.extend_from_slice(&tls.encode_scratch);
                    trim_scratch(&mut tls.encode_scratch);
                    return Ok(out);
                }
                let ThreadLocalZstd {
                    ref mut compressor,
                    ref encode_scratch,
                    ..
                } = *tls;
                let res = ThreadLocalZstd::compress_with_slot(
                    compressor,
                    encode_scratch,
                    3,
                    Some(super::E2EE_FRAME_WIRE),
                );
                trim_scratch(&mut tls.encode_scratch);
                res
            } else {
                let mut fallback = ThreadLocalZstd::new();
                msg.write_json_to_vec(&mut fallback.encode_scratch)?;
                if fallback.encode_scratch.len() < SMALL_E2EE_RAW_JSON_MAX_BYTES {
                    let mut out = Vec::with_capacity(1 + fallback.encode_scratch.len());
                    out.push(super::E2EE_FRAME_WIRE_JSON);
                    out.extend_from_slice(&fallback.encode_scratch);
                    return Ok(out);
                }
                ThreadLocalZstd::compress_with_slot(
                    &mut fallback.compressor,
                    &fallback.encode_scratch,
                    3,
                    Some(super::E2EE_FRAME_WIRE),
                )
            }
        })
    }

    pub(super) fn encode_wire_message(
        msg: &WireMessage,
        level: i32,
        prefix: Option<u8>,
    ) -> Result<Vec<u8>, ProtocolError> {
        ZSTD_TLS.with(|cell| {
            if let Ok(mut tls) = cell.try_borrow_mut() {
                tls.encode_scratch.clear();
                let write_res = msg.write_json_to_vec(&mut tls.encode_scratch);
                if let Err(err) = write_res {
                    trim_scratch(&mut tls.encode_scratch);
                    return Err(err.into());
                }
                // Split borrow: serialize buffer vs compressor inside `tls`.
                let ThreadLocalZstd {
                    ref mut compressor,
                    ref encode_scratch,
                    ..
                } = *tls;
                let res =
                    ThreadLocalZstd::compress_with_slot(compressor, encode_scratch, level, prefix);
                trim_scratch(&mut tls.encode_scratch);
                res
            } else {
                let mut fallback = ThreadLocalZstd::new();
                msg.write_json_to_vec(&mut fallback.encode_scratch)?;
                ThreadLocalZstd::compress_with_slot(
                    &mut fallback.compressor,
                    &fallback.encode_scratch,
                    level,
                    prefix,
                )
            }
        })
    }

    pub(super) fn decode_wire_message(compressed: &[u8]) -> Result<WireMessage, ProtocolError> {
        ZSTD_TLS.with(|cell| {
            if let Ok(mut tls) = cell.try_borrow_mut() {
                let decomp_res = tls.decompress_into_scratch(compressed);
                let res = match decomp_res {
                    Ok(()) => WireMessage::from_json_slice(&tls.decode_scratch).map_err(Into::into),
                    Err(err) => Err(err),
                };
                trim_scratch(&mut tls.decode_scratch);
                res
            } else {
                let mut fallback = ThreadLocalZstd::new();
                fallback.decompress_into_scratch(compressed)?;
                Ok(WireMessage::from_json_slice(&fallback.decode_scratch)?)
            }
        })
    }

    pub(super) fn decompress_wire_raw(compressed: &[u8]) -> Result<Vec<u8>, ProtocolError> {
        ZSTD_TLS.with(|cell| {
            if let Ok(mut tls) = cell.try_borrow_mut() {
                let decomp_res = tls.decompress_into_scratch(compressed);
                let res = match decomp_res {
                    Ok(()) => Ok(tls.decode_scratch.clone()),
                    Err(err) => Err(err),
                };
                trim_scratch(&mut tls.decode_scratch);
                res
            } else {
                let mut fallback = ThreadLocalZstd::new();
                fallback.decompress_into_scratch(compressed)?;
                Ok(fallback.decode_scratch)
            }
        })
    }
}

impl TerminalBinaryFrame {
    pub fn encode(&self) -> Vec<u8> {
        match self {
            Self::Output { slot, data } => {
                let mut buf = Vec::with_capacity(2 + data.len());
                buf.push(0x01);
                buf.push(*slot);
                buf.extend_from_slice(data);
                buf
            }
            Self::Input { slot, data } => {
                let mut buf = Vec::with_capacity(2 + data.len());
                buf.push(0x02);
                buf.push(*slot);
                buf.extend_from_slice(data);
                buf
            }
            Self::Resize { slot, cols, rows } => {
                let mut buf = Vec::with_capacity(6);
                buf.push(0x03);
                buf.push(*slot);
                buf.extend_from_slice(&cols.to_be_bytes());
                buf.extend_from_slice(&rows.to_be_bytes());
                buf
            }
            Self::Snapshot { slot, data } => {
                let mut buf = Vec::with_capacity(2 + data.len());
                buf.push(0x04);
                buf.push(*slot);
                buf.extend_from_slice(data);
                buf
            }
        }
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, ProtocolError> {
        if bytes.len() < 2 {
            return Err(ProtocolError::InvalidBinaryFrame);
        }
        let opcode = bytes[0];
        let slot = bytes[1];
        match opcode {
            0x01 => Ok(Self::Output {
                slot,
                data: bytes[2..].to_vec(),
            }),
            0x02 => Ok(Self::Input {
                slot,
                data: bytes[2..].to_vec(),
            }),
            0x03 => {
                if bytes.len() != 6 {
                    return Err(ProtocolError::InvalidBinaryFrame);
                }
                let cols = u16::from_be_bytes([bytes[2], bytes[3]]);
                let rows = u16::from_be_bytes([bytes[4], bytes[5]]);
                Ok(Self::Resize { slot, cols, rows })
            }
            0x04 => Ok(Self::Snapshot {
                slot,
                data: bytes[2..].to_vec(),
            }),
            _ => Err(ProtocolError::InvalidBinaryFrame),
        }
    }
}

impl MediaBinaryFrame {
    /// Fixed binary layout:
    /// `[16B request_id][8B offset_be][8B total_size_be][1B flags][1B mime_len][mime][1B etag_len][etag][raw_data...]`
    pub fn encode(&self) -> Vec<u8> {
        let mime_bytes = self.mime_type.as_bytes();
        let mime_len = mime_bytes.len().min(u8::MAX as usize);
        let etag_bytes = self.etag.as_bytes();
        let etag_len = etag_bytes.len().min(u8::MAX as usize);
        let mut buf =
            Vec::with_capacity(16 + 8 + 8 + 1 + 1 + mime_len + 1 + etag_len + self.data.len());
        buf.extend_from_slice(self.request_id.as_bytes());
        buf.extend_from_slice(&self.offset_bytes.to_be_bytes());
        buf.extend_from_slice(&self.total_size_bytes.to_be_bytes());
        buf.push(self.flags);
        buf.push(mime_len as u8);
        buf.extend_from_slice(&mime_bytes[..mime_len]);
        buf.push(etag_len as u8);
        buf.extend_from_slice(&etag_bytes[..etag_len]);
        buf.extend_from_slice(&self.data);
        buf
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, ProtocolError> {
        if bytes.len() < 35 {
            return Err(ProtocolError::InvalidBinaryFrame);
        }
        let mut id_bytes = [0u8; 16];
        id_bytes.copy_from_slice(&bytes[0..16]);
        let request_id = Uuid::from_bytes(id_bytes);
        let offset_bytes = u64::from_be_bytes(
            bytes[16..24]
                .try_into()
                .map_err(|_| ProtocolError::InvalidBinaryFrame)?,
        );
        let total_size_bytes = u64::from_be_bytes(
            bytes[24..32]
                .try_into()
                .map_err(|_| ProtocolError::InvalidBinaryFrame)?,
        );
        let flags = bytes[32];
        let mime_len = bytes[33] as usize;
        let mime_end = 34usize.saturating_add(mime_len);
        if bytes.len() < mime_end.saturating_add(1) {
            return Err(ProtocolError::InvalidBinaryFrame);
        }
        let mime_type = std::str::from_utf8(&bytes[34..mime_end])
            .map_err(|_| ProtocolError::InvalidBinaryFrame)?
            .to_string();
        let etag_len = bytes[mime_end] as usize;
        let etag_start = mime_end + 1;
        let etag_end = etag_start.saturating_add(etag_len);
        if bytes.len() < etag_end {
            return Err(ProtocolError::InvalidBinaryFrame);
        }
        let etag = std::str::from_utf8(&bytes[etag_start..etag_end])
            .map_err(|_| ProtocolError::InvalidBinaryFrame)?
            .to_string();
        let data = bytes[etag_end..].to_vec();
        Ok(Self {
            request_id,
            offset_bytes,
            total_size_bytes,
            flags,
            mime_type,
            etag,
            data,
        })
    }

    #[must_use]
    pub fn is_eof(&self) -> bool {
        (self.flags & MEDIA_FRAME_FLAG_EOF) != 0
    }

    #[must_use]
    pub fn is_etag_mismatch(&self) -> bool {
        (self.flags & MEDIA_FRAME_FLAG_ETAG_MISMATCH) != 0
    }

    #[must_use]
    pub fn is_passthrough_original(&self) -> bool {
        (self.flags & MEDIA_FRAME_FLAG_PASSTHROUGH_ORIGINAL) != 0
    }
}
