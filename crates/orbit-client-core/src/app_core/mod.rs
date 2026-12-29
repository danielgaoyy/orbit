//! Headless Multi-Host MVU Application Core (`OrbitAppCore`) shared across:
//! - Desktop: Tauri v2 (macOS & Linux)
//! - iOS 16.4+: Swift + SwiftUI (via `orbit-ffi-uniffi`)
//! - Android (minSdk 29 / targetSdk 36): Kotlin + Jetpack Compose (via `orbit-ffi-uniffi`)
//! - HarmonyOS 7+ (API 26): ArkTS + ArkUI V2 (via `orbit-ffi-ohos`)

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::VoiceRpcError;
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use chrono::Utc;
use orbit_crypto::PairingOffer;
use orbit_protocol::{
    AccountFailoverPolicy, AccountIsolationKind, AccountLoginSession, AccountSwitchMigrationScope,
    AcpAgentAvailability, AcpAgentSpec, AcpProbeResult, ActiveTurnBehavior, AgentProfile,
    AgentStatus, AgentSummary, ArtifactDetail, ArtifactSummary, AttentionState,
    BrowserPolicyConfig, BrowserSessionSummary, CliHarnessInstallJob, CliHarnessStatus,
    CliHarnessUpdateReport, ConditionalTimerRecord, ConditionalTimerState, ConnectedHostSummary,
    ContextOccupancyBreakdown, ConversationFailoverState, ConversationFailoverStatus,
    DiscoveredProject, EffectiveTaskRouteView, EventTriggerDelivery, ExternalMcpServerRecord,
    FailoverReconcileAction, FimConfig, GitBranchListResult, GitCheckoutBranchResult,
    GitCollabQueryResult, GitCommitResult, GitConflictListResult, GitConflictResolution,
    GitCreatePrResult, GitGeneratedCommitMessage, GitMutationOutcome, GitPrStatus, GitPushResult,
    GitRebaseActionResult, GitRebaseStatus, GitResolveConflictResult, GitStashListResult,
    GitStashMutationResult, GitStatusSnapshot, GoalRunRecord, GuardianAuditEntry,
    GuardianPolicyConfig, HookExecutionRecord, HookScope, HostProjectEntry, HostSyncState,
    ImChannelRecord, ImPlatform, ImThreadBinding, InlineEditInput, InlineEditResult,
    KeepAwakeStatus, LifecycleHookRule, LspCodeAction, LspCompletionItem, LspDiagnostic,
    LspHoverInfo, LspLocation, LspReferenceLocation, LspServerStatus, LspSymbolInfo,
    LspWorkspaceEdit, LspWorkspaceEditResult, ManagedSkillRecord, McpProbeResult,
    McpResourceContent, McpToolCallOutcome, MeshMemberSpec, MeshScope, ModelOption,
    MonitorWatchRecord, OrchestrationConfig, OrchestrationSkillInfo, PathScopedRule,
    PendingPermissionSummary, PermissionRuleRecord, PlanApprovalAction, PrPatrolReport,
    PromptBadge, ProviderAccountSlot, ProviderKind, ProviderModelCatalog,
    ProviderMultiAccountCapability, ProviderQuotaSnapshot, ProviderReadinessInfo,
    ProviderSubagentDescriptor, ProviderSubagentEvent, PushDeviceRecord, PushPreferences,
    QueuedPromptView, ReasoningEffort, ResolvePermissionsBatchResult, RuleTriggerMode,
    ScheduleRunRecord, ScheduleSpec, ScheduleTarget, SessionMode, SessionTelemetrySnapshot,
    SkillWriteScope, TaskRole, TaskRouteDecision, TaskRoutingPolicy, TerminalBinaryFrame,
    TerminalSummary, TimelineEvent, TimelineOutlinePrompt, TimelinePayload, TimerCondition,
    ToolCallDetail, ToolCallStatus, UpsertPermissionRuleInput, UsageInsightsSnapshot, WireMessage,
    WorkflowRunRecord, WorkspaceBoardSnapshot, WorkspaceEventKind, WorkspaceEventRecord,
    WorkspaceIsolation, WorkspaceOrganizeEvent, WorkspaceScriptInfo, WorkspaceSummary,
    WorktreeCreateMode, WorktreeHandoffOutcome, WorktreeHandoffPreview,
};
use orbit_protocol::{
    AuditChainVerification, InstalledPluginView, MemoryCategory, MemoryStatus, MigrationConflict,
    OrbitPluginUiSlot, OrbitPluginUiSpec, ProjectMemoryItem, ProjectMemorySearchHit, SandboxPolicy,
    VoiceApprovalSafety, VoiceConfig, VoiceConfigState, VoiceSpeechResult,
    VoiceTranscriptionResult,
};
pub use orbit_store::ClientThreadPref;
pub use orbit_store::OrbitStoreOpenOptions;
use orbit_store::{OrbitStore, StoredClientProject, StoredHostMeta, StoredHostProfile};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::cloud_sync::{
    AuthPollOutcome, CloudAuthFlowStartView, CloudAuthProvider, CloudSyncDevicePollStatus,
    CloudSyncDevicePollView, CloudSyncError, CloudSyncResultView, CloudSyncStatusView,
    LocalHostSyncRecord, OrbitCloudClient, PersistedCloudSyncConfig, SyncedPreferenceEntry,
    VaultConditionalFetch, decrypt_remote_with_cached_key, filter_shareable_endpoints,
    generate_sync_passphrase, is_legacy_ssh_relay_without_ft, is_loopback_endpoint,
    load_fleet_network_from_store, load_sync_config_from_store, load_sync_meta_from_store,
    load_sync_prefs_from_store, merge_cloud_vault_with_network, normalize_cloud_sync_server_url,
    now_unix_ms, push_vault_payload_with_etag, save_fleet_network_to_store,
    save_sync_config_to_store, save_sync_meta_to_store, save_sync_prefs_to_store,
    stored_host_from_synced, unlock_remote_vault_with_passphrase, vault_fingerprint,
};
pub use crate::contract::{
    AccountSlotCreatedView, AccountSlotsSnapshotView, AuditChainExportView,
    BrowserActionResponseView, BrowserSessionsSnapshotView, CancelWorkflowRunRequest,
    ControlGoalRunRequest, ConversationAccountSwitchedView, ConversationSearchHit,
    CreateBrowserSessionRequest, CreateWorkspaceEntryRequest, DeletePathRuleRequest,
    DeleteWorkspaceEntryRequest, EventTriggersSnapshotView, ExecuteBrowserActionRequest,
    ExecuteWorktreeHandoffRequest, ForkAgentRequest, ForkAgentResultView,
    InstructionFileContentView, InstructionFileSavedView, InstructionFilesSnapshotView,
    LifecycleHooksSnapshotView, ListInstructionFilesRequest, MatchPathRulesRequest,
    MatchedPathRulesView, MediaUrlView, PathRulesSnapshotView, PreviewWorktreeHandoffRequest,
    ReadInstructionFileRequest, RemotePreviewTunnelView, RenameWorkspaceEntryRequest,
    SaveInstructionFileRequest, SearchMessagesRequest, SearchMessagesResponse,
    SelectBestOfNWinnerRequest, StartBatchFanoutRequest, StartBestOfNRequest,
    StartDagWorkflowRequest, StartGoalRunRequest, StartMonitorWatchRequest,
    StopMonitorWatchRequest, TaskRoutingPolicySnapshotView, UpdateGoalRunRequest,
    UpsertArtifactRequest, UpsertEventTriggerRequest, UpsertExternalMcpServerRequest,
    UpsertPathRuleRequest, UpsertProjectMemoryRequest, WorkspaceEntryMutationResultView,
    WorkspaceFileWriteResultView, WriteWorkspaceFileRequest,
};
use crate::contract::{GitReposInspectionView, SpawnWorkspacePeerRequest};
use crate::viewmodel::*;
pub use crate::viewmodel::{
    AgentCardView, AskSideQuestionRequest, CliHarnessInstallStartedView, ClientProjectView,
    DirectoryListingView, FleetOverviewView, GitReviewView, HostCapabilitiesSnapshotView,
    HostCardView, HostDetailView, LocalBootstrapStatusView, PromoteSideQuestionRequest,
    SideQuestionEntryView, SideQuestionThreadView, TimelineItemView, WarmSideSessionRequest,
    WarmSideSessionResultView,
};

use crate::desktop_ops::{
    StagedAttachmentInfo, bootstrap_ssh_host_and_pair, discover_local_daemon_pairing_uri,
    discover_local_daemon_pairing_uri_checked, extract_ws_port, normalize_relay_input,
    provision_ssh_tunnel_relay_with_home, read_local_daemon_identity,
    read_local_daemon_identity_in, read_local_daemon_pairing_offer_readonly,
    read_local_daemon_pairing_offer_readonly_in, read_local_daemon_pairing_secret_in,
    read_local_daemon_port, read_local_daemon_relay_url, resolve_orbit_home_dir,
    stage_local_attachment,
};
use crate::render::{
    DiffFileView, HighlightedLineView, RichBlockView, TerminalGridEmulator,
    TerminalScreenDeltaView, TerminalScreenView, detect_language_for_path,
    highlight_code_lines_capped, highlight_code_lines_prefix_bounded, parse_markdown_blocks,
    parse_unified_diff,
};
use crate::stage::{self, SessionInsightsView, StageTurnView};
use crate::{
    ClientCoreError, ClientInboundEvent, HostSessionHandle, connect_via_peer_bridge_with_mesh,
};

const CLOUD_AUTO_SYNC_URGENT_DEBOUNCE_MS: u64 = 1_500;
const CLOUD_AUTO_SYNC_URGENT_MIN_INTERVAL_MS: u64 = 5_000;
const CLOUD_AUTO_SYNC_THROTTLED_MIN_INTERVAL_MS: u64 = 30_000;
const CLOUD_SYNC_ETAG_POLL_INTERVAL_SECS: u64 = 120;
const MAX_PENDING_GIT_DIFF_REQUESTS: usize = 512;
const MAX_PENDING_GIT_STATUS_REQUESTS: usize = 256;
const KV_LOCAL_FLEET_ID: &str = "orbit_local_fleet_id_v1";
const KV_LOCAL_HOST_OPT_OUT: &str = "orbit_local_host_opt_out_v1";
const KV_MESH_TOKEN_CACHE: &str = "orbit_mesh_token_cache_v1";
const KV_MESH_OPT_OUT_TOMBSTONES: &str = "orbit_mesh_opt_out_tombstones_v1";
const KV_PENDING_MESH_MIGRATIONS: &str = "orbit_pending_mesh_migrations_v1";
const MESH_RECONCILE_DEBOUNCE_MS: u64 = 350;
const MESH_AUTH_HEAL_COOLDOWN_SECS: u64 = 15;

pub(super) struct InFlightOutboxEnqueueGuard<'a> {
    core: &'a OrbitAppCore,
    host_ids: Vec<String>,
}

impl<'a> InFlightOutboxEnqueueGuard<'a> {
    pub(super) fn new(core: &'a OrbitAppCore, host_ids: Vec<String>) -> Self {
        Self { core, host_ids }
    }
}

impl Drop for InFlightOutboxEnqueueGuard<'_> {
    fn drop(&mut self) {
        if self.host_ids.is_empty() {
            return;
        }
        if let Ok(mut guard) = self.core.hosts.write() {
            for hid in &self.host_ids {
                if let Some(h) = guard.get_mut(hid) {
                    h.in_flight_outbox_enqueues = h.in_flight_outbox_enqueues.saturating_sub(1);
                }
            }
        }
    }
}

#[macro_use]
mod rpc_mux;
mod attachments;
mod automation_ops;
mod composer_drafts;
mod composer_ops;
mod fleet_mesh;
mod git_review;
mod inbound;
mod login_loopback;
mod message_search;
mod notifications;
mod preview_tunnel;
mod prompt_queue;
mod prompt_send;
mod provider_subagents;
mod queue_steer;
mod replica_writer;
mod stage_cache;
mod state;
mod terminals;
#[cfg(test)]
mod tests;
mod timeline_sync;
mod transcript_export;
mod transport;
mod workspace_ops;

pub use notifications::{
    CoreEventSubscriber, CoreNotification, SubscribeOptions, TerminalBinaryChunk,
    TerminalBinaryReceiver,
};
pub(crate) use state::StageMarkdownCaches;
#[cfg(test)]
pub(crate) use transcript_export::merge_persisted_and_memory_timeline;

use git_review::*;
use notifications::*;
use prompt_queue::{clear_pending_queue_op_by_req, reconcile_pending_queue_ops};
use provider_subagents::*;
use replica_writer::*;
use rpc_mux::*;
use stage_cache::*;
use state::*;
use transport::*;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StagedAttachmentView {
    pub path: String,
    pub filename: String,
    pub size_bytes: u64,
}

pub struct CreateAgentRequest<'a> {
    pub host_id: &'a str,
    pub cwd: &'a str,
    pub extra_dirs: Vec<String>,
    pub provider: ProviderKind,
    pub acp_agent_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<ReasoningEffort>,
    pub fast_mode: Option<bool>,
    pub mode: SessionMode,
    pub initial_prompt: &'a str,
    pub initial_display_prompt: Option<String>,
    pub initial_badges: Vec<PromptBadge>,
    pub worktree_branch: Option<&'a str>,
    pub workspace_id: Option<&'a str>,
    pub handle: Option<String>,
    pub auto_cluster: Option<bool>,
    pub account_slot_id: Option<String>,
    pub command_invocation: Option<orbit_protocol::SlashCommandInvocation>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ManagedSkillContentView {
    pub skill_id: String,
    pub content: String,
    pub etag: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpsertManagedSkillRequest {
    pub host_id: String,
    pub scope: SkillWriteScope,
    #[serde(default)]
    pub cwd: Option<String>,
    pub slug: String,
    pub name: String,
    pub description: String,
    pub content: String,
    pub enabled: bool,
    #[serde(default)]
    pub expected_etag: Option<String>,
    /// Create-only intent: refuse to overwrite an existing skill at this slug. Defaults to `false`
    /// so deserializing an older payload keeps the previous upsert semantics.
    #[serde(default)]
    pub create_only: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImportManagedSkillRequest {
    pub host_id: String,
    pub scope: SkillWriteScope,
    #[serde(default)]
    pub cwd: Option<String>,
    pub source_markdown_or_path: String,
    #[serde(default)]
    pub slug_override: Option<String>,
    /// Optimistic version check for an explicit replace of an existing skill.
    #[serde(default)]
    pub expected_etag: Option<String>,
    /// Create-only intent: refuse to overwrite an existing skill at the resolved slug.
    #[serde(default)]
    pub create_only: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GuardianConfigSnapshotView {
    pub config: GuardianPolicyConfig,
    pub recent_audits: Vec<GuardianAuditEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImChannelsSnapshotView {
    pub channels: Vec<ImChannelRecord>,
    pub bindings: Vec<ImThreadBinding>,
    pub base_webhook_url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImChannelTestResultView {
    pub ok: bool,
    pub detail: String,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct UpsertImChannelRequest {
    #[serde(default)]
    pub channel_id: Option<String>,
    pub name: String,
    pub platform: ImPlatform,
    pub enabled: bool,
    #[serde(default)]
    pub transport_mode: orbit_protocol::ImTransportMode,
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
    #[serde(default = "default_keep_existing_secrets")]
    pub keep_existing_secrets: bool,
    #[serde(default)]
    pub allowed_chat_ids: Vec<String>,
    #[serde(default)]
    pub allowed_user_ids: Vec<String>,
    pub default_workspace_cwd: String,
    pub default_provider: ProviderKind,
    pub default_mode: SessionMode,
    #[serde(default = "default_keep_existing_secrets")]
    pub forward_approvals: bool,
    #[serde(default)]
    pub routing_mode: orbit_protocol::ImRoutingMode,
    #[serde(default)]
    pub router_mirror_policy: orbit_protocol::RouterImMirrorPolicy,
}

impl std::fmt::Debug for UpsertImChannelRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("UpsertImChannelRequest")
            .field("channel_id", &self.channel_id)
            .field("name", &self.name)
            .field("platform", &self.platform)
            .field("enabled", &self.enabled)
            .field("transport_mode", &self.transport_mode)
            .field("app_id", &self.app_id)
            .field(
                "primary_secret",
                &self.primary_secret.as_ref().map(|_| "[REDACTED]"),
            )
            .field(
                "signing_secret",
                &self.signing_secret.as_ref().map(|_| "[REDACTED]"),
            )
            .field("app_token", &self.app_token.as_ref().map(|_| "[REDACTED]"))
            .field("public_key", &self.public_key)
            .field("keep_existing_secrets", &self.keep_existing_secrets)
            .field("allowed_chat_ids", &self.allowed_chat_ids)
            .field("allowed_user_ids", &self.allowed_user_ids)
            .field("default_workspace_cwd", &self.default_workspace_cwd)
            .field("default_provider", &self.default_provider)
            .field("default_mode", &self.default_mode)
            .field("forward_approvals", &self.forward_approvals)
            .finish()
    }
}

fn default_keep_existing_secrets() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PushDevicesSnapshotView {
    pub devices: Vec<PushDeviceRecord>,
    pub preferences: PushPreferences,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PushTestResultView {
    pub attempted: u32,
    pub delivered: u32,
    pub detail: String,
}

pub use orbit_protocol::RegisterPushDeviceRequest;

#[derive(Clone, Serialize, Deserialize)]
pub struct UpdatePushPreferencesRequest {
    pub preferences: PushPreferences,
    #[serde(default)]
    pub gateway_auth_token: Option<String>,
    #[serde(default = "default_keep_existing_secrets")]
    pub keep_existing_gateway_token: bool,
}

impl std::fmt::Debug for UpdatePushPreferencesRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("UpdatePushPreferencesRequest")
            .field("preferences", &self.preferences)
            .field(
                "gateway_auth_token",
                &self.gateway_auth_token.as_ref().map(|_| "[REDACTED]"),
            )
            .field(
                "keep_existing_gateway_token",
                &self.keep_existing_gateway_token,
            )
            .finish()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentTimelineView {
    pub revision: u64,
    pub host_id: String,
    pub agent: Option<AgentCardView>,
    pub items: Vec<TimelineItemView>,
}

/// Incremental `O(delta)` timeline projection so streaming tokens never re-serialize historical blocks over IPC.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentTimelineDeltaView {
    pub revision: u64,
    pub host_id: String,
    pub agent: Option<AgentCardView>,
    pub latest_seq: u64,
    pub upserted_items: Vec<TimelineItemView>,
    pub resolved_permissions: HashMap<String, String>,
    pub resolved_questions: HashMap<String, Vec<Vec<String>>>,
    /// Set to `true` after an authoritative server-side rewind so clients replace their local list.
    #[serde(default)]
    pub reset: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RewindAgentResultView {
    pub agent: AgentCardView,
    pub restored_files: u32,
    pub restored_prompt: Option<String>,
    pub notice: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkspaceFileView {
    pub host_id: String,
    pub cwd: String,
    pub path: String,
    pub resolved_path: String,
    pub language: String,
    /// `"text"` | `"image"` | `"pdf"` | `"audio"` | `"video"` | `"binary"`
    pub content_kind: String,
    pub mime_type: Option<String>,
    pub content: String,
    pub size_bytes: u64,
    pub truncated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub etag: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mtime_unix_ms: Option<i64>,
    #[serde(default)]
    pub writable: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line_ending: Option<String>,
    #[serde(default)]
    pub offset_bytes: u64,
    #[serde(default)]
    pub next_offset_bytes: u64,
    #[serde(default)]
    pub etag_mismatch: bool,
    #[serde(default)]
    pub highlight_truncated: bool,
    pub highlighted_lines: Vec<HighlightedLineView>,
    pub markdown_blocks: Vec<RichBlockView>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SideQuestionStreamEvent {
    SessionMeta {
        request_id: String,
        scope_key: String,
        side_thread_id: String,
        entry_id: String,
        strategy: orbit_protocol::SideQuestionContextStrategy,
        synced_parent_seq: u64,
        parent_latest_seq: u64,
        cache_eligible: bool,
        effective_provider: ProviderKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effective_acp_agent_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effective_model: Option<String>,
        #[serde(default)]
        warm_reused: bool,
    },
    ThinkingDelta {
        request_id: String,
        text_delta: String,
    },
    StepStarted {
        request_id: String,
        step: orbit_protocol::SideQuestionStepRecord,
    },
    StepUpdated {
        request_id: String,
        step: orbit_protocol::SideQuestionStepRecord,
    },
    WriteBlocked {
        request_id: String,
        notice: orbit_protocol::SideQuestionWriteBlockNotice,
    },
    Blocks {
        request_id: String,
        blocks: Vec<RichBlockView>,
    },
    Delta {
        request_id: String,
        text_delta: String,
    },
    Done {
        request_id: String,
        full_text: String,
        error: Option<String>,
        #[serde(default)]
        cancelled: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        usage: Option<orbit_protocol::SideQuestionUsage>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        blocks: Vec<RichBlockView>,
    },
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LocalPushRegistration {
    pub platform: String,
    pub token_registered: bool,
    pub token_preview: Option<String>,
    pub relay_sync_supported: bool,
}

#[derive(Clone, PartialEq, Eq, Hash)]
struct SidebarCacheKey {
    sidebar_data_revision: u64,
    sidebar_mutation_epoch: u64,
    conflict_time_bucket: u64,
    sort: crate::sidebar::SidebarProjectSort,
    filter: crate::sidebar::SidebarThreadFilter,
    query: String,
    active_host_id: Option<String>,
    active_agent_id: Option<String>,
    active_cwd: Option<String>,
}

#[derive(Default)]
struct SidebarViewCache {
    entries: VecDeque<(SidebarCacheKey, Arc<crate::sidebar::FleetSidebarView>)>,
}

impl SidebarViewCache {
    const MAX_ENTRIES: usize = 8;

    fn get(&mut self, key: &SidebarCacheKey) -> Option<Arc<crate::sidebar::FleetSidebarView>> {
        let pos = self.entries.iter().position(|(k, _)| k == key)?;
        let entry = self.entries.remove(pos)?;
        let out = Arc::clone(&entry.1);
        self.entries.push_back(entry);
        Some(out)
    }

    fn insert(&mut self, key: SidebarCacheKey, view: Arc<crate::sidebar::FleetSidebarView>) {
        if let Some(pos) = self.entries.iter().position(|(k, _)| k == &key) {
            self.entries.remove(pos);
        }
        while self.entries.len() >= Self::MAX_ENTRIES {
            self.entries.pop_front();
        }
        self.entries.push_back((key, view));
    }
}

/// Minimum stack size (2 MiB) used for Tokio workers, mobile core bootstrap, and blocking
/// mobile RPC polling so deep SQLite/TLS/async stacks never overflow iOS/Android 512 KB threads.
const MOBILE_MIN_STACK_BYTES: usize = 2 * 1024 * 1024;

thread_local! {
    /// Marks threads already executing inside `OrbitAppCore`'s 2 MiB Tokio `spawn_blocking` pool
    /// so nested `run_mobile_rpc` calls poll directly on the pooled thread instead of spawning a
    /// fresh 2 MiB OS thread per RPC.
    static IN_MOBILE_LARGE_STACK_POOL: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

struct MobileLargeStackPoolGuard(bool);

impl MobileLargeStackPoolGuard {
    fn enter() -> Self {
        let prev = IN_MOBILE_LARGE_STACK_POOL.with(|flag| flag.replace(true));
        Self(prev)
    }
}

impl Drop for MobileLargeStackPoolGuard {
    fn drop(&mut self) {
        let prev = self.0;
        IN_MOBILE_LARGE_STACK_POOL.with(|flag| flag.set(prev));
    }
}

/// Permanently marks the current worker thread as owning a `>= 2 MiB` stack (e.g. a dedicated
/// Apple `OrbitCoreExecutor` lane thread configured with `Thread.stackSize = 2 MiB`) so
/// [`OrbitAppCore::run_mobile_rpc`] polls futures in-place with zero per-RPC OS thread spawns.
pub fn mark_current_thread_has_large_stack() {
    IN_MOBILE_LARGE_STACK_POOL.with(|flag| flag.set(true));
}

pub(crate) fn default_effective_provider_catalogs()
-> &'static [orbit_protocol::ProviderModelCatalog] {
    static DEFAULT_CATALOGS: std::sync::OnceLock<Vec<orbit_protocol::ProviderModelCatalog>> =
        std::sync::OnceLock::new();
    DEFAULT_CATALOGS
        .get_or_init(|| crate::catalog::effective_provider_catalogs(&[]))
        .as_slice()
}

/// Owns the backing multi-thread Tokio runtime and shuts it down cleanly without panicking
/// even when the final `Arc<OrbitAppCore>` reference drops on a Tokio worker thread.
struct OwnedRuntime(Option<tokio::runtime::Runtime>);

impl Drop for OwnedRuntime {
    fn drop(&mut self) {
        if let Some(rt) = self.0.take() {
            if tokio::runtime::Handle::try_current().is_ok() {
                rt.shutdown_background();
            } else {
                rt.shutdown_timeout(Duration::from_millis(250));
            }
        }
    }
}

type UsageInsightsCache =
    Arc<Mutex<HashMap<(String, u32), (std::time::Instant, UsageInsightsSnapshot)>>>;

type StageBuildLockMap = Mutex<HashMap<(String, String), std::sync::Weak<Mutex<()>>>>;

/// Thread-safe, self-contained Rust Application Core with its own background Tokio runtime.
pub struct OrbitAppCore {
    store: Arc<OrbitStore>,
    /// Owned single-sender handle for the batched SQLite replica writer thread.
    /// MUST be declared BEFORE `runtime` so dropping `OrbitAppCore` closes `tx` first,
    /// waking the `spawn_blocking` worker before `tokio::runtime::Runtime::drop` joins it.
    replica_writer: ReplicaWriter,
    is_ephemeral_memory: bool,
    push_registration: Mutex<Option<(String, String)>>,
    hosts: Arc<RwLock<HashMap<String, HostMemoryState>>>,
    projects: Arc<RwLock<HashMap<String, ClientProjectView>>>,
    project_order: Arc<RwLock<Vec<String>>>,
    thread_prefs: Arc<RwLock<HashMap<(String, String), ClientThreadPref>>>,
    pin_order_seq: Arc<AtomicU64>,
    subscribers: Arc<Mutex<Vec<Arc<dyn CoreEventSubscriber>>>>,
    terminal_binary_subscribers: Arc<Mutex<Vec<TerminalBinarySubscriberEntry>>>,
    terminal_binary_sub_seq: Arc<AtomicU64>,
    revision: Arc<AtomicU64>,
    sidebar_data_revision: Arc<AtomicU64>,
    sidebar_mutation_epoch: Arc<AtomicU64>,
    sidebar_cache: Mutex<SidebarViewCache>,
    git_review_cache: Mutex<GitReviewViewCache>,
    /// Per-`(host_id, agent_id)` single-flight locks serializing cold stage rebuilds for the
    /// same conversation (e.g. overlapping hover/mouseDown prewarm and click open) while keeping
    /// distinct conversations 100% parallel.
    stage_build_locks: StageBuildLockMap,
    cloud_sync_client: Arc<RwLock<OrbitCloudClient>>,
    cloud_sync_in_flight: Arc<AtomicBool>,
    cloud_sync_auto_scheduled: Arc<AtomicBool>,
    cloud_sync_urgent_pending: Arc<AtomicBool>,
    cloud_sync_last_auto_ms: Arc<AtomicU64>,
    cloud_sync_backoff_until_ms: Arc<AtomicU64>,
    cloud_sync_consecutive_errors: Arc<AtomicU32>,
    cloud_sync_mutex: Arc<tokio::sync::Mutex<()>>,
    fleet_relay_fabric_in_flight: Arc<AtomicBool>,
    fleet_relay_auto_attempted: Arc<AtomicBool>,
    mesh_reconcile_scheduled: Arc<AtomicBool>,
    mesh_reconcile_mutex: Arc<tokio::sync::Mutex<()>>,
    mesh_auth_heal_cooldowns: Mutex<HashMap<(String, String), Instant>>,
    cloud_initial_pull_done: Arc<AtomicBool>,
    last_vault_fingerprint: Arc<RwLock<Option<String>>>,
    account_default_mode: Arc<RwLock<Option<(SessionMode, i64)>>>,
    ui_prefs: Arc<RwLock<orbit_protocol::ClientUiPrefsState>>,
    client_instance_id: String,
    draft_coalescer: Arc<ComposerDraftCoalescer>,
    media_server: Arc<crate::media_server::MediaServerState>,
    app_in_background: Arc<AtomicBool>,
    pending_bg_resync: Arc<AtomicBool>,
    network_online: Arc<AtomicBool>,
    network_is_cellular: Arc<AtomicBool>,
    last_route_was_relay: Arc<RwLock<HashMap<String, bool>>>,
    cloud_sync_poll_eligible: Arc<AtomicBool>,
    usage_insights_cache: UsageInsightsCache,
    local_bootstrap_status: Arc<RwLock<LocalBootstrapStatusView>>,
    local_bootstrap_in_flight: Arc<AtomicBool>,
    local_orbit_home: Option<std::path::PathBuf>,
    configured_worker_threads: usize,
    /// Handle to the owned Tokio runtime (cheaply cloneable, safe to use from any thread).
    runtime: tokio::runtime::Handle,
    /// MUST remain the LAST field so all channel senders (especially `replica_writer`) drop
    /// before the owned Tokio runtime shuts down its blocking workers.
    _runtime_guard: OwnedRuntime,
}

impl Drop for OrbitAppCore {
    fn drop(&mut self) {
        // Close and join the batched SQLite replica writer thread when dropping outside a Tokio
        // worker so `Arc<OrbitStore>` (and any exclusive advisory lock) releases deterministically
        // before immediate reopen or process exit.
        self.replica_writer.shutdown_and_join();
    }
}

const CONNECT_QUOTA_REFRESH_COOLDOWN: Duration = Duration::from_secs(30);
const MOBILE_CONNECT_QUOTA_REFRESH_COOLDOWN: Duration = Duration::from_secs(300);
const EXPLICIT_QUOTA_REFRESH_DEBOUNCE: Duration = Duration::from_secs(5);
const USAGE_INSIGHTS_CACHE_TTL: Duration = Duration::from_secs(60);

fn should_send_quota_refresh(
    last_sent_at: &mut Option<std::time::Instant>,
    now: std::time::Instant,
    cooldown: Duration,
) -> bool {
    if let Some(prev) = *last_sent_at
        && now.saturating_duration_since(prev) < cooldown
    {
        return false;
    }
    *last_sent_at = Some(now);
    true
}

impl OrbitAppCore {
    pub fn register_push_token(
        &self,
        platform: String,
        token: String,
    ) -> Result<LocalPushRegistration, String> {
        let clean_platform = platform.trim().to_ascii_lowercase();
        let clean_token = token.trim().to_string();
        if clean_platform.is_empty() {
            return Err("push platform cannot be empty".to_string());
        }
        if clean_token.is_empty() {
            return Err("push token cannot be empty".to_string());
        }
        let preview = mask_push_token(&clean_token);
        let mut guard = self
            .push_registration
            .lock()
            .map_err(|_| "push registration lock poisoned".to_string())?;
        *guard = Some((clean_platform.clone(), preview.clone()));
        Ok(LocalPushRegistration {
            platform: clean_platform,
            token_registered: true,
            token_preview: Some(preview),
            relay_sync_supported: false,
        })
    }

    pub fn unregister_push_token(&self, platform: String) -> Result<(), String> {
        let clean_platform = platform.trim().to_ascii_lowercase();
        let mut guard = self
            .push_registration
            .lock()
            .map_err(|_| "push registration lock poisoned".to_string())?;
        if guard
            .as_ref()
            .is_some_and(|(existing, _)| clean_platform.is_empty() || existing == &clean_platform)
        {
            *guard = None;
        }
        Ok(())
    }

    pub fn push_registration_status(&self) -> LocalPushRegistration {
        match self.push_registration.lock() {
            Ok(guard) => match guard.as_ref() {
                Some((platform, token)) => LocalPushRegistration {
                    platform: platform.clone(),
                    token_registered: true,
                    token_preview: Some(token.clone()),
                    relay_sync_supported: false,
                },
                None => LocalPushRegistration {
                    platform: String::new(),
                    token_registered: false,
                    token_preview: None,
                    relay_sync_supported: false,
                },
            },
            Err(_) => LocalPushRegistration {
                platform: String::new(),
                token_registered: false,
                token_preview: None,
                relay_sync_supported: false,
            },
        }
    }
}

/// Default Tokio worker thread count for native desktop clients (clamped to `4..=8`).
pub fn default_desktop_worker_threads() -> usize {
    std::thread::available_parallelism()
        .map(|n| n.get().clamp(4, 8))
        .unwrap_or(4)
}

/// Configuration for [`OrbitAppCore::open_with_options`].
#[derive(Default)]
pub struct OrbitCoreOpenOptions {
    /// Automatically discover and connect to the host-local Orbit Daemon (`~/.orbit`).
    pub auto_discover_local_daemon: bool,
    /// Optional 32-byte platform master key for column-level AES-GCM secret encryption.
    pub master_key: Option<zeroize::Zeroizing<[u8; 32]>>,
    /// Acquire a non-blocking exclusive OS advisory file lock (`<db_path>.lock`) for the lifetime
    /// of this [`OrbitAppCore`], failing closed with [`StoreError::DatabaseLocked`] if another
    /// Orbit process already owns the database.
    pub require_exclusive_lock: bool,
    /// Optional bounded retry window when acquiring the exclusive advisory lock (e.g., during
    /// rapid relaunch while a previous process finishes closing WAL). `None` fails immediately.
    pub lock_retry_timeout: Option<Duration>,
    /// Optional legacy source SQLite database used to seed the target path via SQLite's online
    /// backup API on first launch without mutating the source file's tables or triggers.
    pub backup_seed_from: Option<std::path::PathBuf>,
    /// Optional Tokio runtime worker thread count (clamped to `1..=8`; defaults to `2`).
    pub worker_threads: Option<usize>,
    /// Optional callback invoked once on each Tokio worker thread startup (e.g., to configure
    /// platform thread QoS in FFI bridges while keeping `orbit-client-core` free of `unsafe`).
    pub on_worker_thread_start: Option<Arc<dyn Fn() + Send + Sync>>,
    /// Optional explicit `$ORBIT_HOME` directory for local daemon discovery and OS IPC dialing
    /// (avoids mutating process-wide environment variables in custom-home launches and tests).
    pub local_orbit_home: Option<std::path::PathBuf>,
}

impl std::fmt::Debug for OrbitCoreOpenOptions {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OrbitCoreOpenOptions")
            .field(
                "auto_discover_local_daemon",
                &self.auto_discover_local_daemon,
            )
            .field("has_master_key", &self.master_key.is_some())
            .field("require_exclusive_lock", &self.require_exclusive_lock)
            .field("lock_retry_timeout", &self.lock_retry_timeout)
            .field("backup_seed_from", &self.backup_seed_from)
            .field("worker_threads", &self.worker_threads)
            .field(
                "has_on_worker_thread_start",
                &self.on_worker_thread_start.is_some(),
            )
            .field("local_orbit_home", &self.local_orbit_home)
            .finish()
    }
}

impl OrbitCoreOpenOptions {
    /// Recommended open profile for native macOS/desktop clients: enables local daemon discovery,
    /// exclusive cross-process locking (with bounded relaunch retry), desktop Tokio worker
    /// concurrency (`4..=8`), optional Keychain master key, and optional one-time online backup
    /// seeding from a legacy DB.
    pub fn desktop_native(
        master_key: Option<[u8; 32]>,
        backup_seed_from: Option<std::path::PathBuf>,
    ) -> Self {
        Self {
            auto_discover_local_daemon: true,
            master_key: master_key.map(zeroize::Zeroizing::new),
            require_exclusive_lock: true,
            lock_retry_timeout: Some(Duration::from_millis(1500)),
            backup_seed_from,
            worker_threads: Some(default_desktop_worker_threads()),
            on_worker_thread_start: None,
            local_orbit_home: None,
        }
    }
}

impl OrbitAppCore {
    pub fn open(
        local_db_path: impl AsRef<Path>,
        auto_discover_local_daemon: bool,
    ) -> Result<Arc<Self>, ClientCoreError> {
        Self::open_with_options(
            local_db_path,
            OrbitCoreOpenOptions {
                auto_discover_local_daemon,
                ..Default::default()
            },
        )
    }

    /// Open a mobile database with a 32-byte master key supplied by the platform.
    pub fn open_with_master_key(
        local_db_path: impl AsRef<Path>,
        master_key: Option<[u8; 32]>,
    ) -> Result<Arc<Self>, ClientCoreError> {
        Self::open_with_options_and_key(local_db_path, false, master_key)
    }

    fn open_with_options_and_key(
        local_db_path: impl AsRef<Path>,
        auto_discover_local_daemon: bool,
        master_key: Option<[u8; 32]>,
    ) -> Result<Arc<Self>, ClientCoreError> {
        Self::open_with_options(
            local_db_path,
            OrbitCoreOpenOptions {
                auto_discover_local_daemon,
                master_key: master_key.map(zeroize::Zeroizing::new),
                ..Default::default()
            },
        )
    }

    /// Open an [`OrbitAppCore`] with full storage, locking, online backup seeding, local daemon
    /// discovery, and Tokio worker configuration.
    pub fn open_with_options(
        local_db_path: impl AsRef<Path>,
        opts: OrbitCoreOpenOptions,
    ) -> Result<Arc<Self>, ClientCoreError> {
        let path_buf = local_db_path.as_ref().to_path_buf();
        let store_opts = OrbitStoreOpenOptions {
            master_key: opts.master_key,
            require_exclusive_lock: opts.require_exclusive_lock,
            lock_retry_timeout: opts.lock_retry_timeout,
            backup_seed_from: opts.backup_seed_from,
            // Client replica DBs sit on top of OS page cache; 4 read-pool connections × 2 MiB
            // (+ 1 write connection × 2 MiB = 10 MiB ceiling vs 80 MiB) preserves full concurrent
            // WAL read throughput during sidebar switches (stage hydration + composer draft +
            // read watermark + prewarm) while keeping user-space SQLite cache lean.
            read_pool_size: Some(4),
            cache_size_kib: Some(2_000),
        };
        let auto_discover_local_daemon = opts.auto_discover_local_daemon;
        let worker_threads = opts.worker_threads.unwrap_or(2).clamp(1, 8);
        let on_worker_thread_start = opts.on_worker_thread_start;
        let local_orbit_home = opts.local_orbit_home;

        let open_inner = move || {
            let store = Arc::new(OrbitStore::open_with_options(&path_buf, store_opts)?);
            if let Ok(purged) = store.purge_legacy_client_timeline_events()
                && purged > 0
            {
                tracing::info!(
                    purged_rows = purged,
                    "Purged legacy daemon timeline_events rows from client replica database"
                );
            }
            let cache_dir = path_buf.parent().map(|p| p.join("media_cache"));
            Self::from_store(
                store,
                auto_discover_local_daemon,
                false,
                cache_dir,
                worker_threads,
                on_worker_thread_start,
                local_orbit_home,
            )
        };
        #[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
        {
            std::thread::Builder::new()
                .name("orbit-core-open".to_string())
                .stack_size(MOBILE_MIN_STACK_BYTES)
                .spawn(open_inner)
                .map_err(|e| {
                    ClientCoreError::Handshake(format!("core bootstrap thread spawn failed: {e}"))
                })?
                .join()
                .map_err(|_| {
                    ClientCoreError::Handshake(
                        "core bootstrap thread terminated unexpectedly".into(),
                    )
                })?
        }
        #[cfg(not(any(target_os = "ios", target_os = "android", target_env = "ohos")))]
        {
            open_inner()
        }
    }

    /// Configured Tokio worker thread count for this core instance.
    pub fn configured_worker_threads(&self) -> usize {
        self.configured_worker_threads
    }

    #[cfg(unix)]
    pub(crate) fn runtime_handle(&self) -> tokio::runtime::Handle {
        self.runtime.clone()
    }

    pub fn open_in_memory() -> Result<Arc<Self>, ClientCoreError> {
        Self::open_in_memory_with_discovery(false)
    }

    pub fn open_in_memory_with_discovery(
        auto_discover_local_daemon: bool,
    ) -> Result<Arc<Self>, ClientCoreError> {
        let store = Arc::new(OrbitStore::open_in_memory()?);
        Self::from_store(store, auto_discover_local_daemon, true, None, 2, None, None)
    }

    pub(crate) fn effective_local_orbit_home(&self) -> Option<std::path::PathBuf> {
        self.local_orbit_home
            .clone()
            .or_else(resolve_orbit_home_dir)
    }

    pub(crate) fn effective_local_daemon_identity(&self) -> Option<(String, String)> {
        match self.local_orbit_home.as_deref() {
            Some(dir) => read_local_daemon_identity_in(dir),
            None => read_local_daemon_identity(),
        }
    }

    pub(crate) fn effective_local_daemon_offer(&self) -> Option<orbit_crypto::PairingOffer> {
        match self.local_orbit_home.as_deref() {
            Some(dir) => read_local_daemon_pairing_offer_readonly_in(dir),
            None => read_local_daemon_pairing_offer_readonly(),
        }
    }

    fn from_store(
        store: Arc<OrbitStore>,
        auto_discover_local_daemon: bool,
        is_ephemeral_memory: bool,
        media_cache_dir: Option<std::path::PathBuf>,
        worker_threads: usize,
        on_worker_thread_start: Option<Arc<dyn Fn() + Send + Sync>>,
        local_orbit_home: Option<std::path::PathBuf>,
    ) -> Result<Arc<Self>, ClientCoreError> {
        let worker_threads = worker_threads.clamp(1, 8);
        let mut rt_builder = tokio::runtime::Builder::new_multi_thread();
        rt_builder
            .worker_threads(worker_threads)
            .thread_name("orbit-core-worker")
            .thread_stack_size(MOBILE_MIN_STACK_BYTES)
            .enable_all();
        if let Some(hook) = on_worker_thread_start {
            rt_builder.on_thread_start(move || hook());
        }
        let runtime_owned = rt_builder
            .build()
            .map_err(|e| ClientCoreError::Handshake(format!("tokio init failed: {e}")))?;
        let runtime = runtime_owned.handle().clone();

        let mut initial_prefs: HashMap<(String, String), ClientThreadPref> = HashMap::new();
        let mut max_pin_order = unix_ms_now();
        if let Ok(saved_prefs) = store.list_client_thread_prefs() {
            for pref in saved_prefs {
                if pref.pinned_order > 0 {
                    max_pin_order = max_pin_order.max(pref.pinned_order as u64);
                }
                initial_prefs.insert((pref.host_id.clone(), pref.agent_id.clone()), pref);
            }
        }

        let local_identity = match local_orbit_home.as_deref() {
            Some(dir) => read_local_daemon_identity_in(dir),
            None => read_local_daemon_identity(),
        };

        let mut initial_hosts = HashMap::new();
        if let Ok(saved) = store.list_client_hosts() {
            for h in saved {
                let is_saved_local = local_identity
                    .as_ref()
                    .is_some_and(|(id, pubkey)| *id == h.host_id && *pubkey == h.daemon_pubkey_b64);
                let route_mode = HostRouteMode::from_opt_str(h.meta.route_mode.as_deref());
                let strip_loopback = should_strip_remote_loopback(
                    is_saved_local,
                    h.meta.ssh_alias.as_deref(),
                    route_mode,
                    h.relay_url.as_deref(),
                    &h.direct_endpoints,
                );
                let direct_endpoints: Vec<String> = h
                    .direct_endpoints
                    .into_iter()
                    .filter(|ep| {
                        !orbit_crypto::is_tun_benchmark_endpoint(ep)
                            && (!strip_loopback || !is_loopback_endpoint(ep))
                    })
                    .collect();
                let bridge_host_ids = h.meta.bridge_host_ids;
                let profile = SavedHostProfile {
                    host_id: h.host_id.clone(),
                    hostname: h.display_name,
                    custom_name: h.meta.custom_name,
                    ssh_alias: h.meta.ssh_alias,
                    route_mode,
                    remote_daemon_port: h.meta.remote_daemon_port.unwrap_or(6868),
                    custom_direct_endpoint: h.meta.custom_direct_endpoint,
                    daemon_pubkey_b64: h.daemon_pubkey_b64,
                    direct_endpoints,
                    relay_url: h.relay_url,
                    pairing_secret: h.pairing_secret,
                    pairing_secret_updated_at_ms: h.meta.pairing_secret_updated_at_ms,
                    mesh_participate: h.mesh_participate,
                    state: HostConnectionState::Disconnected,
                };
                let mut mem = HostMemoryState::new(profile);
                mem.is_local = is_saved_local;
                mem.bridge_host_ids = bridge_host_ids;
                if let Ok(ws_list) = store.list_replica_workspaces(&h.host_id) {
                    mem.workspaces = ws_list;
                }
                if let Ok(ag_list) = store.list_replica_agents(&h.host_id) {
                    if !ag_list.is_empty() {
                        mem.initial_agents_hydrated = true;
                    }
                    for mut ag in ag_list {
                        if matches!(
                            ag.status,
                            AgentStatus::Running { .. }
                                | AgentStatus::Initializing
                                | AgentStatus::AutonomousWakeup { .. }
                                | AgentStatus::Waiting { .. }
                        ) {
                            ag.status = AgentStatus::Idle;
                            ag.foreground_phase = None;
                        }
                        initial_prefs
                            .entry((h.host_id.clone(), ag.agent_id.clone()))
                            .or_insert_with(|| ClientThreadPref {
                                host_id: h.host_id.clone(),
                                agent_id: ag.agent_id.clone(),
                                seen_seq: ag.latest_seq,
                                is_pinned: false,
                                pinned_order: 0,
                                updated_at_ms: 0,
                            });
                        mem.agents.insert(ag.agent_id.clone(), ag);
                    }
                }
                initial_hosts.insert(h.host_id, mem);
            }
        }

        let local_host_opted_out = store
            .get_client_kv(KV_LOCAL_HOST_OPT_OUT)
            .ok()
            .flatten()
            .is_some_and(|v| matches!(v.trim(), "1" | "true"));

        let maybe_local_offer = match local_orbit_home.as_deref() {
            Some(dir) => read_local_daemon_pairing_offer_readonly_in(dir),
            None => read_local_daemon_pairing_offer_readonly(),
        };
        if auto_discover_local_daemon
            && !local_host_opted_out
            && let Some(offer) = maybe_local_offer
        {
            let local_port = extract_ws_port(&offer.direct_endpoints).unwrap_or(6868);
            let offer_label = offer.normalized_label();
            let mut endpoints: Vec<String> = offer
                .direct_endpoints
                .into_iter()
                .filter(|ep| !orbit_crypto::is_tun_benchmark_endpoint(ep))
                .collect();
            let loopback = format!("ws://127.0.0.1:{local_port}/ws");
            if !endpoints.contains(&loopback) {
                endpoints.insert(0, loopback);
            }
            if let Some(existing) = initial_hosts.get_mut(&offer.host_id) {
                if existing.profile.daemon_pubkey_b64 == offer.daemon_pubkey_b64 {
                    existing.is_local = true;
                    existing.profile.direct_endpoints = endpoints;
                    existing.profile.remote_daemon_port = local_port;
                    if existing.profile.pairing_secret != offer.pairing_secret {
                        existing.profile.pairing_secret = offer.pairing_secret;
                        existing.profile.pairing_secret_updated_at_ms = now_unix_ms();
                    } else if existing.profile.pairing_secret_updated_at_ms == 0 {
                        existing.profile.pairing_secret_updated_at_ms = now_unix_ms();
                    }
                    if offer.relay_url.is_some() {
                        existing.profile.relay_url = offer.relay_url;
                    }
                    let _ = store.upsert_client_host(&existing.to_stored_host());
                }
            } else {
                let mut mem = HostMemoryState::new(SavedHostProfile {
                    host_id: offer.host_id.clone(),
                    hostname: offer.hostname,
                    custom_name: offer_label,
                    ssh_alias: None,
                    route_mode: HostRouteMode::Auto,
                    remote_daemon_port: local_port,
                    custom_direct_endpoint: None,
                    daemon_pubkey_b64: offer.daemon_pubkey_b64,
                    direct_endpoints: endpoints,
                    relay_url: offer.relay_url,
                    pairing_secret: offer.pairing_secret,
                    pairing_secret_updated_at_ms: now_unix_ms(),
                    mesh_participate: true,
                    state: HostConnectionState::Disconnected,
                });
                mem.is_local = true;
                let _ = store.upsert_client_host(&mem.to_stored_host());
                initial_hosts.insert(offer.host_id, mem);
            }
        }

        let mut initial_projects = HashMap::new();
        if let Ok(saved_projs) = store.list_client_projects() {
            for p in saved_projs {
                initial_projects.insert(
                    p.project_id.clone(),
                    ClientProjectView {
                        project_id: p.project_id,
                        host_id: p.host_id,
                        name: p.name,
                        directories: p.directories,
                        updated_at_ms: p.updated_at_ms,
                    },
                );
            }
        }

        let initial_project_order: Vec<String> = store
            .get_client_kv("project_order")
            .ok()
            .flatten()
            .and_then(|raw| serde_json::from_str::<Vec<String>>(&raw).ok())
            .unwrap_or_default();

        let mut initial_ui_prefs: orbit_protocol::ClientUiPrefsState = store
            .get_client_kv(orbit_protocol::KV_CLIENT_UI_PREFS_V2)
            .ok()
            .flatten()
            .and_then(|raw| serde_json::from_str(&raw).ok())
            .unwrap_or_default();
        if initial_ui_prefs.is_empty() {
            let legacy = load_sync_prefs_from_store(&store);
            let mut migrated = false;
            for (k, entry) in legacy {
                let mask =
                    initial_ui_prefs.merge_cloud_pref_entry(&k, &entry.value, entry.updated_at_ms);
                if mask.any_changed {
                    migrated = true;
                }
            }
            if migrated && let Ok(raw) = serde_json::to_string(&initial_ui_prefs) {
                let _ = store.set_client_kv(
                    orbit_protocol::KV_CLIENT_UI_PREFS_V2,
                    &raw,
                    initial_ui_prefs.max_updated_at_ms().max(1),
                );
            }
        }
        let initial_account_default_mode = initial_ui_prefs
            .default_session_mode
            .as_ref()
            .and_then(|v| parse_session_mode_str(&v.value).map(|m| (m, v.updated_at_ms)));

        let replica_writer = ReplicaWriter::new(Arc::clone(&store), &runtime_owned);
        let initial_cloud_sync_poll_eligible = {
            let cfg = load_sync_config_from_store(&store);
            cfg.auto_sync_enabled
                && cfg.is_signed_in()
                && cfg.derived_key().is_some()
                && cfg.last_error_kind != Some(crate::cloud_sync::CloudSyncErrorKind::AuthExpired)
        };

        // Post-upgrade client startup housekeeping:
        // 1. If a prior local bootstrap `KV_LOCAL_FLEET_ID` drifted from canonical `net.fleet_id`,
        //    queue `MigrateMeshScope(local_id -> fleet_id)` so daemons retire any leftover links.
        // 2. Prune bloated historical `relay_urls` down to active relays so reconnects never dial
        //    long-dead relays.
        if let Some(mut net) = load_fleet_network_from_store(&store) {
            let host_ids: Vec<String> = initial_hosts.keys().cloned().collect();
            if let Some(canonical_fid) = net
                .fleet_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                && let Ok(Some(prev_local)) = store.get_client_kv(KV_LOCAL_FLEET_ID)
            {
                let prev_clean = prev_local.trim();
                if !prev_clean.is_empty() && prev_clean != canonical_fid {
                    Self::record_pending_mesh_migration_for_hosts(
                        &store,
                        &host_ids,
                        prev_clean,
                        &canonical_fid,
                    );
                    let _ = store.set_client_kv(KV_LOCAL_FLEET_ID, &canonical_fid, now_unix_ms());
                }
            }
            let active_host_relays: Vec<String> = initial_hosts
                .values()
                .filter_map(|h| h.profile.relay_url.clone())
                .collect();
            if crate::cloud_sync::prune_stale_fleet_relay_urls(&mut net, &active_host_relays) {
                let _ = save_fleet_network_to_store(&store, &net);
            }
        }

        let core = Arc::new(Self {
            runtime,
            _runtime_guard: OwnedRuntime(Some(runtime_owned)),
            store,
            replica_writer,
            is_ephemeral_memory,
            push_registration: Mutex::default(),
            hosts: Arc::new(RwLock::new(initial_hosts)),
            projects: Arc::new(RwLock::new(initial_projects)),
            project_order: Arc::new(RwLock::new(initial_project_order)),
            thread_prefs: Arc::new(RwLock::new(initial_prefs)),
            pin_order_seq: Arc::new(AtomicU64::new(max_pin_order.saturating_add(1))),
            subscribers: Arc::new(Mutex::new(Vec::new())),
            terminal_binary_subscribers: Arc::new(Mutex::new(Vec::new())),
            terminal_binary_sub_seq: Arc::new(AtomicU64::new(1)),
            revision: Arc::new(AtomicU64::new(1)),
            sidebar_data_revision: Arc::new(AtomicU64::new(1)),
            sidebar_mutation_epoch: Arc::new(AtomicU64::new(0)),
            sidebar_cache: Mutex::new(SidebarViewCache::default()),
            git_review_cache: Mutex::new(GitReviewViewCache::default()),
            stage_build_locks: Mutex::new(HashMap::new()),
            cloud_sync_client: Arc::new(RwLock::new(OrbitCloudClient::new())),
            cloud_sync_in_flight: Arc::new(AtomicBool::new(false)),
            cloud_sync_auto_scheduled: Arc::new(AtomicBool::new(false)),
            cloud_sync_urgent_pending: Arc::new(AtomicBool::new(false)),
            cloud_sync_last_auto_ms: Arc::new(AtomicU64::new(0)),
            cloud_sync_backoff_until_ms: Arc::new(AtomicU64::new(0)),
            cloud_sync_consecutive_errors: Arc::new(AtomicU32::new(0)),
            cloud_sync_mutex: Arc::new(tokio::sync::Mutex::new(())),
            fleet_relay_fabric_in_flight: Arc::new(AtomicBool::new(false)),
            fleet_relay_auto_attempted: Arc::new(AtomicBool::new(false)),
            mesh_reconcile_scheduled: Arc::new(AtomicBool::new(false)),
            mesh_reconcile_mutex: Arc::new(tokio::sync::Mutex::new(())),
            mesh_auth_heal_cooldowns: Mutex::new(HashMap::new()),
            cloud_initial_pull_done: Arc::new(AtomicBool::new(false)),
            last_vault_fingerprint: Arc::new(RwLock::new(None)),
            account_default_mode: Arc::new(RwLock::new(initial_account_default_mode)),
            ui_prefs: Arc::new(RwLock::new(initial_ui_prefs)),
            client_instance_id: format!("cli_{}", Uuid::new_v4().simple()),
            draft_coalescer: Arc::new(ComposerDraftCoalescer::default()),
            media_server: Arc::new(crate::media_server::MediaServerState::new(media_cache_dir)),
            app_in_background: Arc::new(AtomicBool::new(false)),
            pending_bg_resync: Arc::new(AtomicBool::new(false)),
            network_online: Arc::new(AtomicBool::new(true)),
            network_is_cellular: Arc::new(AtomicBool::new(false)),
            last_route_was_relay: Arc::new(RwLock::new(HashMap::new())),
            cloud_sync_poll_eligible: Arc::new(AtomicBool::new(initial_cloud_sync_poll_eligible)),
            usage_insights_cache: Arc::new(Mutex::new(HashMap::new())),
            local_bootstrap_status: Arc::new(RwLock::new(LocalBootstrapStatusView {
                stage: "idle".to_string(),
                error: None,
                opted_out: local_host_opted_out,
            })),
            local_bootstrap_in_flight: Arc::new(AtomicBool::new(false)),
            local_orbit_home,
            configured_worker_threads: worker_threads,
        });
        {
            let weak_core = Arc::downgrade(&core);
            let coalescer = Arc::clone(&core.draft_coalescer);
            core.runtime.spawn(async move {
                loop {
                    let (due_batch, next_due) = {
                        let now = std::time::Instant::now();
                        let Ok(mut pending) = coalescer.pending.lock() else {
                            break;
                        };
                        let mut due: Vec<(String, PendingComposerDraftSend)> = Vec::new();
                        let mut earliest: Option<std::time::Instant> = None;
                        let keys: Vec<(String, String)> = pending.keys().cloned().collect();
                        for key in keys {
                            if let Some(entry) = pending.get(&key) {
                                if entry.due_at <= now {
                                    if let Some(removed) = pending.remove(&key) {
                                        due.push((key.0, removed));
                                    }
                                } else {
                                    earliest = Some(match earliest {
                                        Some(cur) => cur.min(entry.due_at),
                                        None => entry.due_at,
                                    });
                                }
                            }
                        }
                        (due, earliest)
                    };
                    if weak_core.strong_count() == 0 {
                        break;
                    }
                    if !due_batch.is_empty() {
                        let Some(core_strong) = weak_core.upgrade() else {
                            break;
                        };
                        for (host_id, item) in due_batch {
                            core_strong.flush_composer_draft_wire(
                                &host_id,
                                &item.scope_key,
                                item.text,
                                item.config,
                                item.updated_at_ms,
                            );
                        }
                    }
                    match next_due {
                        Some(deadline) => {
                            let wait =
                                deadline.saturating_duration_since(std::time::Instant::now());
                            if !wait.is_zero() {
                                tokio::select! {
                                    _ = tokio::time::sleep(wait) => {}
                                    _ = coalescer.notify.notified() => {}
                                }
                            }
                        }
                        None => {
                            coalescer.notify.notified().await;
                        }
                    }
                }
            });
        }
        if !core.store.is_replica_fts_backfill_done() {
            let weak_store = Arc::downgrade(&core.store);
            core.runtime.spawn(async move {
                const BACKFILL_BATCH_SIZE: usize = 200;
                const MAX_CONSECUTIVE_ERRORS: u32 = 5;
                let mut consecutive_errors: u32 = 0;
                loop {
                    let Some(store_step) = weak_store.upgrade() else {
                        break;
                    };
                    let step = tokio::task::spawn_blocking(move || {
                        store_step.backfill_replica_fts_batch(BACKFILL_BATCH_SIZE)
                    })
                    .await;
                    match step {
                        Ok(Ok(progress)) => {
                            consecutive_errors = 0;
                            if progress.done {
                                break;
                            }
                            tokio::time::sleep(Duration::from_millis(15)).await;
                        }
                        Ok(Err(err)) => {
                            consecutive_errors += 1;
                            tracing::warn!(
                                error = %err,
                                attempt = consecutive_errors,
                                "replica FTS5 backfill batch failed"
                            );
                            if consecutive_errors >= MAX_CONSECUTIVE_ERRORS {
                                tracing::warn!(
                                    "aborting replica FTS5 background backfill after repeated errors"
                                );
                                break;
                            }
                            let backoff_ms = 50u64
                                .saturating_mul(1u64 << (consecutive_errors - 1).min(4))
                                .min(1000);
                            tokio::time::sleep(Duration::from_millis(backoff_ms)).await;
                        }
                        Err(join_err) => {
                            tracing::warn!(
                                error = %join_err,
                                "replica FTS5 backfill worker task aborted"
                            );
                            break;
                        }
                    }
                }
            });
        }
        if !core.is_ephemeral_memory {
            let _ = core.store.prune_stale_outbox(7 * 24 * 60 * 60 * 1000);
            let boot_cfg = load_sync_config_from_store(&core.store);
            if let Some(until_ms) = boot_cfg.backoff_until_ms
                && until_ms > 0
            {
                core.cloud_sync_backoff_until_ms
                    .fetch_max(until_ms as u64, Ordering::SeqCst);
            }
            core.refresh_cloud_sync_poll_eligible(&boot_cfg);
            core.spawn_cloud_sync_etag_poller();
            if core.store.cloud_dirty_revision().ok().flatten().is_some()
                && boot_cfg.last_error_kind
                    != Some(crate::cloud_sync::CloudSyncErrorKind::AuthExpired)
            {
                core.schedule_cloud_auto_sync(false);
            }
        }
        Ok(core)
    }

    pub fn subscribe(&self, sub: Arc<dyn CoreEventSubscriber>) {
        self.subscribe_with_options(SubscribeOptions::default(), sub);
    }

    pub fn subscribe_coalesced(&self, min_interval_ms: u64, sub: Arc<dyn CoreEventSubscriber>) {
        self.subscribe_with_options(
            SubscribeOptions {
                min_interval_ms,
                include_terminal_raw_bytes: false,
            },
            sub,
        );
    }

    pub fn subscribe_with_options(
        &self,
        options: SubscribeOptions,
        sub: Arc<dyn CoreEventSubscriber>,
    ) {
        let wrapped: Arc<dyn CoreEventSubscriber> = if options.min_interval_ms == 0 {
            if options.include_terminal_raw_bytes {
                sub
            } else {
                Arc::new(StripTerminalBytesSubscriber { downstream: sub })
            }
        } else {
            Arc::new(CoalescingSubscriber::new(
                sub,
                self.runtime.clone(),
                Duration::from_millis(options.min_interval_ms),
                options.include_terminal_raw_bytes,
            ))
        };
        if let Ok(mut guard) = self.subscribers.lock() {
            guard.push(wrapped);
        }
    }

    pub fn replace_subscribers(
        &self,
        options: SubscribeOptions,
        sub: Arc<dyn CoreEventSubscriber>,
    ) {
        let wrapped: Arc<dyn CoreEventSubscriber> = if options.min_interval_ms == 0 {
            if options.include_terminal_raw_bytes {
                sub
            } else {
                Arc::new(StripTerminalBytesSubscriber { downstream: sub })
            }
        } else {
            Arc::new(CoalescingSubscriber::new(
                sub,
                self.runtime.clone(),
                Duration::from_millis(options.min_interval_ms),
                options.include_terminal_raw_bytes,
            ))
        };
        if let Ok(mut guard) = self.subscribers.lock() {
            guard.clear();
            guard.push(wrapped);
        }
    }

    pub fn discover_local_daemon_uri(&self) -> Option<String> {
        discover_local_daemon_pairing_uri()
    }

    fn emit(&self, make_event: impl FnOnce(u64) -> CoreNotification) {
        let mut ev = make_event(0);
        // Bump `sidebar_data_revision` strictly BEFORE `revision` (`SeqCst`) so any concurrent
        // `fleet_sidebar()` loading `rev` first and `sidebar_data_revision` second can never stamp
        // a post-mutation `rev` onto a pre-mutation cached sidebar view.
        if ev.affects_sidebar() {
            self.sidebar_data_revision.fetch_add(1, Ordering::SeqCst);
        }
        let rev = self.revision.fetch_add(1, Ordering::SeqCst) + 1;
        ev.set_revision(rev);
        if self.app_in_background.load(Ordering::Relaxed) {
            self.pending_bg_resync.store(true, Ordering::Relaxed);
            return;
        }
        let subs = self
            .subscribers
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        for s in subs {
            s.on_notification(ev.clone());
        }
    }

    /// Reclaim Rust-side in-memory caches in response to OS memory pressure or idle/background
    /// maintenance:
    /// - `0` (soft background/idle trim): preserves `SyntaxSet`, bounded highlight/diagram caches,
    ///   `sidebar_cache`, and per-host markdown caches while keeping up to 6 warm sessions so
    ///   returning to the app never suffers cold syntax-set deserialization or re-highlight stalls.
    /// - `1` (moderate OS pressure): also clears `sidebar_cache`, diagram, highlight, and markdown
    ///   caches while keeping active + running sessions.
    /// - `2+` (critical OS pressure): additionally drops `SyntaxSet` and keeps only the active session.
    pub fn on_memory_pressure(&self, level: u8) {
        if let Ok(mut cache) = self.usage_insights_cache.lock() {
            cache.clear();
        }
        if let Ok(mut gr) = self.git_review_cache.lock() {
            *gr = GitReviewViewCache::default();
        }
        self.media_server.trim_for_memory_pressure(level);
        if level >= 1 {
            if let Ok(mut sb) = self.sidebar_cache.lock() {
                *sb = SidebarViewCache::default();
            }
            crate::diagram::clear_diagram_render_cache();
            crate::render::clear_code_highlight_cache();
        }
        if level >= 2 {
            crate::render::clear_syntax_set_cache();
        }
        if let Ok(mut guard) = self.hosts.write() {
            for h in guard.values_mut() {
                h.trim_for_memory_pressure_level(level);
            }
        }
        self.store.shrink_memory();
    }

    pub(super) fn refresh_cloud_sync_poll_eligible(
        &self,
        cfg: &crate::cloud_sync::PersistedCloudSyncConfig,
    ) {
        let eligible = cfg.auto_sync_enabled
            && cfg.is_signed_in()
            && cfg.derived_key().is_some()
            && cfg.last_error_kind != Some(crate::cloud_sync::CloudSyncErrorKind::AuthExpired);
        self.cloud_sync_poll_eligible
            .store(eligible, Ordering::Relaxed);
    }

    pub fn fleet_overview(&self) -> FleetOverviewView {
        let rev = self.revision.load(Ordering::SeqCst);
        let cards = self
            .hosts
            .read()
            .map(|g| g.values().map(HostMemoryState::to_card).collect())
            .unwrap_or_default();
        let projects = self
            .projects
            .read()
            .map(|g| g.values().cloned().collect())
            .unwrap_or_default();
        let order = self
            .project_order
            .read()
            .map(|g| g.clone())
            .unwrap_or_default();
        let mut view = project_fleet_overview(rev, cards, projects, order);
        view.local_bootstrap = self.local_bootstrap_status();
        view
    }

    pub fn is_local_host_opted_out(&self) -> bool {
        self.store
            .get_client_kv(KV_LOCAL_HOST_OPT_OUT)
            .ok()
            .flatten()
            .is_some_and(|v| matches!(v.trim(), "1" | "true"))
    }

    pub fn set_local_host_opted_out(&self, opted_out: bool) {
        let _ = self.store.set_client_kv(
            KV_LOCAL_HOST_OPT_OUT,
            if opted_out { "1" } else { "0" },
            now_unix_ms(),
        );
        if let Ok(mut guard) = self.local_bootstrap_status.write() {
            guard.opted_out = opted_out;
            if opted_out {
                guard.stage = "idle".to_string();
                guard.error = None;
            }
        }
    }

    pub fn local_bootstrap_status(&self) -> LocalBootstrapStatusView {
        self.local_bootstrap_status
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub(super) fn set_local_bootstrap_status(&self, stage: &str, error: Option<String>) {
        let changed = if let Ok(mut guard) = self.local_bootstrap_status.write() {
            let next_stage = stage.to_string();
            if guard.stage != next_stage || guard.error != error {
                guard.stage = next_stage;
                guard.error = error;
                true
            } else {
                false
            }
        } else {
            false
        };
        if changed {
            self.emit(|revision| CoreNotification::FleetChanged { revision });
        }
    }

    /// Non-blocking unified local daemon bootstrap for Desktop & native macOS:
    /// stages the bundled `orbit` runtime if needed, attaches with 0ms restart if the local daemon
    /// is already healthy, or starts `orbit daemon up`, then upserts and dials the local host.
    ///
    /// Honors `KV_LOCAL_HOST_OPT_OUT` unless `force_retry` is `true` (explicit user retry/re-add).
    pub fn ensure_local_daemon_ready_async(self: &Arc<Self>, force_retry: bool) {
        let is_desktop = cfg!(any(
            target_os = "macos",
            all(target_os = "linux", not(target_env = "ohos")),
        ));
        let is_ios_simulator =
            cfg!(target_os = "ios") && std::env::var_os("SIMULATOR_HOST_HOME").is_some();
        if !is_desktop && !is_ios_simulator {
            return;
        }
        if force_retry {
            self.set_local_host_opted_out(false);
        } else if self.is_local_host_opted_out() {
            return;
        }
        if self
            .local_bootstrap_in_flight
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }

        let core = Arc::clone(self);
        self.runtime.spawn(async move {
            struct BootstrapFlightGuard(Arc<AtomicBool>);
            impl Drop for BootstrapFlightGuard {
                fn drop(&mut self) {
                    self.0.store(false, Ordering::SeqCst);
                }
            }
            let _flight_guard = BootstrapFlightGuard(Arc::clone(&core.local_bootstrap_in_flight));

            let stage_core = Arc::clone(&core);
            let daemon_res = crate::local_daemon::ensure_local_daemon_running(move |stage| {
                stage_core.set_local_bootstrap_status(stage, None);
            })
            .await;

            if let Err(err) = daemon_res {
                // Even if `orbit` binary wasn't found, a manually started daemon might already
                // have persisted its credentials on disk. Check read-only before failing.
                if core.effective_local_daemon_offer().is_none() {
                    tracing::warn!(error = %err, "Local daemon auto-bootstrap failed");
                    core.set_local_bootstrap_status("failed", Some(err));
                    return;
                }
            }

            let offer = match core.effective_local_daemon_offer() {
                Some(offer) => offer,
                None => match tokio::task::spawn_blocking(discover_local_daemon_pairing_uri_checked)
                    .await
                    .ok()
                    .and_then(Result::ok)
                    .and_then(|uri| PairingOffer::from_qr_uri(&uri).ok())
                {
                    Some(offer) => offer,
                    None => {
                        core.set_local_bootstrap_status(
                            "failed",
                            Some(
                                "Local Orbit daemon started, but pairing credentials were not found in $ORBIT_HOME."
                                    .to_string(),
                            ),
                        );
                        return;
                    }
                },
            };

            let Ok(uri) = offer.to_qr_uri() else {
                core.set_local_bootstrap_status(
                    "failed",
                    Some("Failed to encode local Orbit daemon pairing offer.".to_string()),
                );
                return;
            };

            let already_online = core
                .hosts
                .read()
                .ok()
                .and_then(|g| {
                    g.get(&offer.host_id).map(|h| {
                        h.is_local
                            && h.session.is_some()
                            && h.profile.state != HostConnectionState::Disconnected
                            && h.profile.pairing_secret == offer.pairing_secret
                            && h.profile.remote_daemon_port
                                == extract_ws_port(&offer.direct_endpoints).unwrap_or(6868)
                    })
                })
                .unwrap_or(false);

            if already_online {
                core.set_local_bootstrap_status("ready", None);
                return;
            }

            core.set_local_bootstrap_status("connecting", None);
            if let Err(err) = core.pair_host_internal(&uri, None) {
                tracing::warn!(error = %err, "Failed to register local daemon host after bootstrap");
                core.set_local_bootstrap_status("failed", Some(err.to_string()));
            }
        });
    }

    pub fn host_detail(&self, host_id: &str) -> Option<HostDetailView> {
        let rev = self.revision.load(Ordering::SeqCst);
        let guard = self.hosts.read().ok()?;
        let state = guard.get(host_id)?;
        let prefs_guard = self.thread_prefs.read().ok();
        let active_subagent_parents = collect_parents_with_running_subagents(&guard);
        let active_parents_for_host: std::collections::HashSet<&str> = active_subagent_parents
            .iter()
            .filter_map(|(hid, aid)| (hid == host_id).then_some(aid.as_str()))
            .collect();
        let prefs_for_host: std::collections::HashMap<&str, &ClientThreadPref> = prefs_guard
            .as_ref()
            .map(|p| {
                p.iter()
                    .filter_map(|((hid, aid), pref)| {
                        (hid == host_id).then_some((aid.as_str(), pref))
                    })
                    .collect()
            })
            .unwrap_or_default();
        let armed_timer_agents = collect_agents_with_armed_timers(state);
        let active_goal_agents = collect_agents_with_active_goals(state);
        let mut agents: Vec<AgentCardView> = state
            .agents
            .values()
            .map(|a| {
                let pref = prefs_for_host.get(a.agent_id.as_str()).copied();
                let has_running_subagents = active_parents_for_host.contains(a.agent_id.as_str());
                let has_armed_cond_timer = armed_timer_agents.contains(&a.agent_id);
                let has_active_goal = active_goal_agents.contains(&a.agent_id);
                let mut card = agent_to_card_view_with_async_state(
                    a,
                    pref,
                    has_running_subagents,
                    has_armed_cond_timer,
                    has_active_goal,
                );
                annotate_agent_card_queue_state(&mut card, state);
                card
            })
            .collect();
        agents.sort_by(crate::sidebar::compare_agent_cards_by_recent_human_prompt);
        let provider_catalogs = if let Some(ref cached) = state.cached_effective_provider_catalogs {
            (**cached).clone()
        } else if state.provider_catalogs.is_empty() {
            default_effective_provider_catalogs().to_vec()
        } else {
            crate::catalog::effective_provider_catalogs(&state.provider_catalogs)
        };
        Some(HostDetailView {
            revision: rev,
            host: state.to_card(),
            discovered_projects: state.discovered_projects.clone(),
            directory_listing: state.directory_listing.clone(),
            models_by_provider: state.models_by_provider.clone(),
            workspaces: state.workspaces.clone(),
            agents,
            last_created_agent_id: state.last_created_agent_id.clone(),
            replaced_optimistic_agents: state.replaced_optimistic_agents.clone(),
            quotas: state.quotas.clone(),
            provider_catalogs,
            terminals: state.terminals.clone(),
            active_terminal_id: state.active_terminal_id.clone(),
            active_terminal_slot: state.active_terminal_slot,
            profiles: state.profiles.clone(),
            schedules: state.schedules.clone(),
            conditional_timers: state.conditional_timers.clone(),
            connected_hosts: state.connected_hosts.clone(),
            orchestration_config: state.orchestration_config.clone(),
            orchestration_skills: state.orchestration_skills.clone(),
            managed_skills: state.managed_skills.clone(),
            keep_awake_status: state.keep_awake_status.clone(),
            workspace_scripts: state.workspace_scripts.clone(),
            pending_permissions: state.pending_permissions.clone(),
            provider_subagents: state.provider_subagents.clone(),
            git_repos_by_cwd: state.git_repos_by_cwd.clone(),
            workspace_boards: state.workspace_boards.clone(),
            workspace_events: state.workspace_events.clone(),
            workspace_organize_status: state.workspace_organize_status.clone(),
            host_sync_state: state.host_sync_state.clone(),
            acp_agents: state.acp_agents.clone(),
            artifacts: state.artifacts.clone(),
            goal_runs: state.goal_runs.clone(),
            monitor_watches: state.monitor_watches.clone(),
            workflow_runs: state.workflow_runs.clone(),
            task_routing_policy: state.task_routing_policy.clone(),
            effective_task_routes: state.effective_task_routes.clone(),
            routing_ready_provider_count: state.routing_ready_provider_count,
            routing_distinct_family_count: state.routing_distinct_family_count,
            account_slots: state.account_slots.clone(),
            account_capabilities: state.account_capabilities.clone(),
            account_failover_policy: state.account_failover_policy.clone(),
            active_failovers: state.active_failovers.clone(),
            active_account_logins: state.active_account_logins.clone(),
            provider_readiness: state.provider_readiness.clone(),
            cli_install_jobs: state.cli_install_jobs.clone(),
        })
    }

    /// Unified sidebar + Launchpad snapshot computed centrally in Rust so Desktop, iOS,
    /// Android, and HarmonyOS share identical project grouping, worktree deduplication,
    /// unread/attention triage, pinned threads, and active git branch resolution.
    pub fn fleet_sidebar(
        &self,
        sort: crate::sidebar::SidebarProjectSort,
        filter: crate::sidebar::SidebarThreadFilter,
        query: &str,
        active_host_id: Option<&str>,
        active_agent_id: Option<&str>,
        active_cwd: Option<&str>,
    ) -> crate::sidebar::FleetSidebarView {
        let rev = self.revision.load(Ordering::SeqCst);
        let sidebar_data_revision = self.sidebar_data_revision.load(Ordering::SeqCst);
        let sidebar_mutation_epoch = self.sidebar_mutation_epoch.load(Ordering::SeqCst);
        let now_ms = unix_ms_now();
        let conflict_time_bucket = now_ms / 30_000;
        let cache_key = SidebarCacheKey {
            sidebar_data_revision,
            sidebar_mutation_epoch,
            conflict_time_bucket,
            sort,
            filter,
            query: query.to_string(),
            active_host_id: active_host_id.map(ToOwned::to_owned),
            active_agent_id: active_agent_id.map(ToOwned::to_owned),
            active_cwd: active_cwd.map(ToOwned::to_owned),
        };
        if let Ok(mut cache) = self.sidebar_cache.lock()
            && let Some(cached) = cache.get(&cache_key)
        {
            let mut view = (*cached).clone();
            view.revision = rev;
            return view;
        }

        struct OwnedSidebarHostData {
            host_id: String,
            host_name: String,
            workspaces: Vec<WorkspaceSummary>,
            discovered_projects: Vec<DiscoveredProject>,
            agents: Vec<(AgentCardView, i64)>,
            active_git_branch: Option<String>,
            git_repos_by_cwd: HashMap<String, GitReposInspectionView>,
            workspace_conflict_ids: HashSet<String>,
        }

        // Snapshot all shared inputs inside a tight lexical scope and IMMEDIATELY drop
        // `hosts`, `projects`, `thread_prefs`, `project_order`, and `ui_prefs` read guards
        // BEFORE running `build_fleet_sidebar_with_ui_prefs`!
        let (
            pinned_projects,
            project_order,
            host_inputs_owned,
            hidden_project_keys,
            collapsed_project_ids,
            collapsed_workspace_ids,
            thread_manual_order,
        ) = {
            let hosts_guard = self.hosts.read().ok();
            let projs_guard = self.projects.read().ok();
            let prefs_guard = self.thread_prefs.read().ok();

            let pinned_projects: Vec<ClientProjectView> = projs_guard
                .as_ref()
                .map(|g| g.values().cloned().collect())
                .unwrap_or_default();
            let project_order: Vec<String> = self
                .project_order
                .read()
                .map(|g| g.clone())
                .unwrap_or_default();

            let mut host_inputs_owned: Vec<OwnedSidebarHostData> = Vec::new();

            if let Some(ref hg) = hosts_guard {
                let active_subagent_parents = collect_parents_with_running_subagents(hg);
                for (hid, state) in hg.iter() {
                    let armed_timer_agents = collect_agents_with_armed_timers(state);
                    let active_goal_agents = collect_agents_with_active_goals(state);
                    let agents_with_order: Vec<(AgentCardView, i64)> = state
                        .agents
                        .values()
                        .map(|a| {
                            let pref = prefs_guard
                                .as_ref()
                                .and_then(|p| p.get(&(hid.clone(), a.agent_id.clone())));
                            let order = pref
                                .map(|p| p.pinned_order)
                                .unwrap_or(0)
                                .max(a.pinned_order);
                            let has_running_subagents = active_subagent_parents
                                .contains(&(hid.clone(), a.agent_id.clone()));
                            (
                                agent_to_card_view_with_async_state(
                                    a,
                                    pref,
                                    has_running_subagents,
                                    armed_timer_agents.contains(&a.agent_id),
                                    active_goal_agents.contains(&a.agent_id),
                                ),
                                order,
                            )
                        })
                        .collect();

                    let active_branch = if active_host_id == Some(hid.as_str()) {
                        active_cwd.and_then(|cwd| {
                            let norm_cwd = state.canonical_git_cwd(cwd);
                            let gs = state
                                .git_statuses
                                .get(&norm_cwd)
                                .or_else(|| state.git_statuses.get(cwd));
                            crate::sidebar::active_git_branch_from_state(
                                gs,
                                &state.workspaces,
                                &state.discovered_projects,
                                cwd,
                            )
                        })
                    } else {
                        None
                    };

                    let workspace_conflict_ids: HashSet<String> = state
                        .workspace_events
                        .iter()
                        .filter_map(|(ws_id, evs)| {
                            let all_peers_idle = !state.agents.values().any(|a| {
                                a.workspace_id == *ws_id
                                    && a.archived_at.is_none()
                                    && !a.background
                                    && matches!(
                                        a.status,
                                        AgentStatus::Running { .. }
                                            | AgentStatus::AutonomousWakeup { .. }
                                            | AgentStatus::AwaitingPermission { .. }
                                    )
                            });
                            let active = orbit_protocol::compute_active_workspace_conflicts(
                                evs,
                                0,
                                Some(now_ms as i64),
                                all_peers_idle,
                            );
                            (!active.is_empty()).then(|| ws_id.clone())
                        })
                        .collect();

                    host_inputs_owned.push(OwnedSidebarHostData {
                        host_id: hid.clone(),
                        host_name: state.effective_display_name(),
                        workspaces: state.workspaces.clone(),
                        discovered_projects: state.discovered_projects.clone(),
                        agents: agents_with_order,
                        active_git_branch: active_branch,
                        git_repos_by_cwd: state.git_repos_by_cwd.clone(),
                        workspace_conflict_ids,
                    });
                }
            }

            // Drop hosts/projects/prefs guards before reading `ui_prefs`.
            drop(prefs_guard);
            drop(projs_guard);
            drop(hosts_guard);

            let (
                hidden_project_keys,
                collapsed_project_ids,
                collapsed_workspace_ids,
                thread_manual_order,
            ) = self
                .ui_prefs
                .read()
                .ok()
                .map(|g| {
                    let hidden: HashSet<String> = g
                        .hidden_project_keys
                        .iter()
                        .filter(|(_, v)| v.value)
                        .map(|(k, _)| k.clone())
                        .collect();
                    let collapsed_proj: HashSet<String> = g
                        .collapsed_project_ids
                        .iter()
                        .filter(|(_, v)| v.value)
                        .map(|(k, _)| k.clone())
                        .collect();
                    let collapsed_ws: HashSet<String> = g
                        .collapsed_workspace_ids
                        .iter()
                        .filter(|(_, v)| v.value)
                        .map(|(k, _)| k.clone())
                        .collect();
                    let manual_order: std::collections::BTreeMap<String, Vec<String>> = g
                        .thread_manual_order
                        .iter()
                        .filter(|(_, v)| !v.value.is_empty())
                        .map(|(k, v)| (k.clone(), v.value.clone()))
                        .collect();
                    (hidden, collapsed_proj, collapsed_ws, manual_order)
                })
                .unwrap_or_default();

            (
                pinned_projects,
                project_order,
                host_inputs_owned,
                hidden_project_keys,
                collapsed_project_ids,
                collapsed_workspace_ids,
                thread_manual_order,
            )
        };

        let host_inputs: Vec<crate::sidebar::SidebarHostInput<'_>> = host_inputs_owned
            .iter()
            .map(|item| crate::sidebar::SidebarHostInput {
                host_id: item.host_id.as_str(),
                host_name: item.host_name.as_str(),
                workspaces: item.workspaces.as_slice(),
                discovered_projects: item.discovered_projects.as_slice(),
                agents: item.agents.clone(),
                active_git_branch: item.active_git_branch.clone(),
                git_repos_by_cwd: &item.git_repos_by_cwd,
                workspace_conflict_ids: &item.workspace_conflict_ids,
            })
            .collect();

        let built = crate::sidebar::build_fleet_sidebar_with_ui_prefs(
            crate::sidebar::FleetSidebarParams {
                revision: rev,
                hosts: host_inputs,
                pinned_projects: &pinned_projects,
                project_order: &project_order,
                sort,
                filter,
                query,
                active_host_id,
                active_agent_id,
                active_cwd,
            },
            crate::sidebar::SidebarUiStateOverlay {
                hidden_project_keys: (!hidden_project_keys.is_empty())
                    .then_some(&hidden_project_keys),
                collapsed_project_ids: (!collapsed_project_ids.is_empty())
                    .then_some(&collapsed_project_ids),
                collapsed_workspace_ids: (!collapsed_workspace_ids.is_empty())
                    .then_some(&collapsed_workspace_ids),
                thread_manual_order: (!thread_manual_order.is_empty())
                    .then_some(&thread_manual_order),
            },
        );
        // Only cache when sidebar data revisions did not advance while building outside locks.
        if self.sidebar_data_revision.load(Ordering::SeqCst) == sidebar_data_revision
            && self.sidebar_mutation_epoch.load(Ordering::SeqCst) == sidebar_mutation_epoch
            && let Ok(mut cache) = self.sidebar_cache.lock()
        {
            cache.insert(cache_key, Arc::new(built.clone()));
        }
        built
    }

    pub fn fallback_provider_catalogs(&self) -> Vec<ProviderModelCatalog> {
        ProviderKind::all()
            .iter()
            .copied()
            .map(crate::catalog::fallback_provider_catalog)
            .collect()
    }

    pub fn bridge_info(&self) -> crate::contract::BridgeInfoView {
        crate::contract::BridgeInfoView {
            protocol_version: crate::contract::CLIENT_BRIDGE_PROTOCOL_VERSION,
            core_version: env!("CARGO_PKG_VERSION").to_string(),
            capabilities: vec![
                "agent_stage_delta".into(),
                "fleet_sidebar".into(),
                "thread_prefs".into(),
                "model_selection".into(),
                "composer_v2".into(),
                "mention_ranking".into(),
                "multislot_terminal".into(),
                "side_question".into(),
                "rewind".into(),
                #[cfg(feature = "diagram-renderer")]
                "native_diagrams".into(),
                "fts5_search".into(),
                "transcript_export".into(),
            ],
        }
    }

    pub fn render_diagram(
        &self,
        req: crate::diagram::RenderDiagramRequest,
    ) -> crate::diagram::RenderDiagramView {
        crate::diagram::render_diagram(&req)
    }

    pub fn fleet_sidebar_by_request(
        &self,
        req: &crate::contract::FleetSidebarRequest,
    ) -> crate::sidebar::FleetSidebarView {
        let (sort, filter) = if req.use_persisted_prefs {
            let prefs = self.ui_preferences();
            (
                prefs.sidebar_sort_mode.into(),
                prefs.sidebar_filter_mode.into(),
            )
        } else {
            (req.sort, req.filter)
        };
        self.fleet_sidebar(
            sort,
            filter,
            &req.query,
            req.active_host_id.as_deref(),
            req.active_agent_id.as_deref(),
            req.active_cwd.as_deref(),
        )
    }

    /// Returns the strongly-typed cross-device UI preference view backed by SQLite + dual-path sync.
    pub fn ui_preferences(&self) -> orbit_protocol::ClientUiPreferencesView {
        let rev = self.revision.load(Ordering::SeqCst);
        self.ui_prefs
            .read()
            .map(|g| g.to_view(rev))
            .unwrap_or_else(|_| orbit_protocol::ClientUiPrefsState::default().to_view(rev))
    }

    /// Applies an incremental preference patch locally, persists to `client_kv["client_ui_prefs_v2"]`,
    /// broadcasts over connected Orbit Daemons (Channel 1 real-time sync), and schedules E2EE Cloud
    /// Vault sync (Channel 2 offline roaming).
    pub fn update_ui_preferences(
        self: &Arc<Self>,
        patch: orbit_protocol::ClientUiPreferencesPatch,
    ) -> Result<orbit_protocol::ClientUiPreferencesView, ClientCoreError> {
        self.apply_ui_preferences_patch_inner(patch, false)
    }

    /// One-time migration helper that seeds unset preference fields from legacy client storage
    /// (`localStorage` / `UserDefaults` / `SharedPreferences` / `OrbitPreferences`) at timestamp `1`
    /// without ever overwriting newer synced values.
    pub fn seed_ui_preferences_if_unset(
        self: &Arc<Self>,
        patch: orbit_protocol::ClientUiPreferencesPatch,
    ) -> Result<orbit_protocol::ClientUiPreferencesView, ClientCoreError> {
        self.apply_ui_preferences_patch_inner(patch, true)
    }

    fn apply_ui_preferences_patch_inner(
        self: &Arc<Self>,
        patch: orbit_protocol::ClientUiPreferencesPatch,
        only_if_unset: bool,
    ) -> Result<orbit_protocol::ClientUiPreferencesView, ClientCoreError> {
        let now_ms = unix_ms_now() as i64;
        let (mask, snapshot_state, default_mode_sync) = {
            let mut guard = self
                .ui_prefs
                .write()
                .map_err(|_| ClientCoreError::LockPoisoned)?;
            let mask = guard.apply_patch(patch, now_ms, only_if_unset);
            if mask.any_changed {
                let raw = serde_json::to_string(&*guard)
                    .map_err(|e| ClientCoreError::Transport(e.to_string()))?;
                let ts = guard.max_updated_at_ms().max(now_ms);
                self.store
                    .set_client_kv(orbit_protocol::KV_CLIENT_UI_PREFS_V2, &raw, ts)?;
            }
            let mode_sync = if mask.default_mode_changed {
                guard
                    .default_session_mode
                    .as_ref()
                    .and_then(|v| parse_session_mode_str(&v.value).map(|m| (m, v.updated_at_ms)))
            } else {
                None
            };
            (mask, guard.clone(), mode_sync)
        };

        if let Some((mode, ts)) = default_mode_sync {
            self.set_account_default_mode(mode, ts);
        }

        if mask.any_changed {
            self.broadcast_ui_prefs_to_online_hosts(&snapshot_state, None);
            if !only_if_unset {
                self.schedule_cloud_auto_sync(false);
            }
            self.emit(|revision| CoreNotification::UiPreferencesChanged { revision });
            if mask.sidebar_changed {
                self.emit(|revision| CoreNotification::FleetChanged { revision });
            }
        }

        Ok(self.ui_preferences())
    }

    fn broadcast_ui_prefs_to_online_hosts(
        &self,
        state: &orbit_protocol::ClientUiPrefsState,
        exclude_host_id: Option<&str>,
    ) {
        if state.is_empty() {
            return;
        }
        let target_hosts: Vec<String> = self
            .hosts
            .read()
            .ok()
            .map(|guard| {
                guard
                    .iter()
                    .filter(|(hid, h)| {
                        h.session.is_some() && exclude_host_id.is_none_or(|ex| ex != hid.as_str())
                    })
                    .map(|(hid, _)| hid.clone())
                    .collect()
            })
            .unwrap_or_default();
        for hid in target_hosts {
            self.dispatch_wire(
                &hid,
                WireMessage::MergeHostClientUiPrefs {
                    request_id: Uuid::new_v4(),
                    prefs: Box::new(state.clone()),
                },
            );
        }
    }

    /// Reorders pinned conversations globally (`"{host_id}::{agent_id}"`, top-to-bottom), persists
    /// strictly descending `pinned_order` values into `client_thread_prefs`, syncs per-host slices
    /// to online Orbit Daemons (`ReorderPinnedAgents`), and schedules Cloud Vault sync.
    pub fn reorder_pinned_agents(
        self: &Arc<Self>,
        ordered_keys: Vec<String>,
    ) -> Result<Vec<String>, ClientCoreError> {
        let mut parsed: Vec<(String, String, String)> = Vec::new();
        let mut seen: HashSet<(String, String)> = HashSet::new();
        for raw in ordered_keys {
            let trimmed = raw.trim();
            if let Some((hid, aid)) = trimmed.split_once("::") {
                let h = hid.trim();
                let a = aid.trim();
                if !h.is_empty() && !a.is_empty() && seen.insert((h.to_string(), a.to_string())) {
                    parsed.push((h.to_string(), a.to_string(), format!("{h}::{a}")));
                }
            }
        }
        if parsed.is_empty() {
            return Ok(Vec::new());
        }

        let now_ms = unix_ms_now() as i64;
        let step = parsed.len() as u64;
        let base_order = (self
            .pin_order_seq
            .fetch_add(step.saturating_add(1), Ordering::SeqCst)
            .saturating_add(step))
        .max((now_ms as u64).saturating_add(step)) as i64;
        self.pin_order_seq
            .fetch_max((base_order as u64).saturating_add(1), Ordering::SeqCst);

        // Build next preferences from a single read snapshot, persist to SQLite outside all
        // RwLocks, then apply memory updates in one brief lock acquisition per map.
        let mut prepared: Vec<(String, String, i64, ClientThreadPref)> =
            Vec::with_capacity(parsed.len());
        let mut per_host: HashMap<String, Vec<String>> = HashMap::new();
        {
            let prefs_read = self.thread_prefs.read().ok();
            for (idx, (hid, aid, _)) in parsed.iter().enumerate() {
                let next_order = base_order.saturating_sub(idx as i64);
                let mut next_pref = prefs_read
                    .as_ref()
                    .and_then(|g| g.get(&(hid.clone(), aid.clone())).cloned())
                    .unwrap_or(ClientThreadPref {
                        host_id: hid.clone(),
                        agent_id: aid.clone(),
                        seen_seq: 0,
                        is_pinned: true,
                        pinned_order: next_order,
                        updated_at_ms: now_ms,
                    });
                next_pref.is_pinned = true;
                next_pref.pinned_order = next_order;
                next_pref.updated_at_ms = next_pref.updated_at_ms.saturating_add(1).max(now_ms);
                prepared.push((hid.clone(), aid.clone(), next_order, next_pref));
                per_host.entry(hid.clone()).or_default().push(aid.clone());
            }
        }
        for (_, _, _, next_pref) in &prepared {
            self.store.upsert_client_thread_pref(next_pref)?;
        }
        if let Ok(mut guard) = self.thread_prefs.write() {
            for (hid, aid, _, next_pref) in &prepared {
                guard.insert((hid.clone(), aid.clone()), next_pref.clone());
            }
        }
        if let Ok(mut hosts) = self.hosts.write() {
            for (hid, aid, next_order, _) in &prepared {
                if let Some(h) = hosts.get_mut(hid)
                    && let Some(ag) = h.agents.get_mut(aid)
                {
                    ag.is_pinned = true;
                    ag.pinned_order = *next_order;
                }
            }
        }

        for (hid, agent_ids) in per_host {
            self.dispatch_wire_or_queue(
                &hid,
                WireMessage::ReorderPinnedAgents {
                    request_id: Uuid::new_v4(),
                    ordered_agent_ids: agent_ids,
                    updated_at_ms: base_order,
                },
            );
        }
        self.schedule_cloud_auto_sync(false);
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        Ok(parsed.into_iter().map(|(_, _, k)| k).collect())
    }

    pub fn update_host_config_request(
        self: &Arc<Self>,
        req: crate::contract::UpdateHostConfigRequest,
    ) -> Result<HostCardView, ClientCoreError> {
        self.update_host_config(
            &req.host_id,
            req.custom_name,
            req.route_mode,
            req.ssh_alias,
            req.remote_daemon_port,
            req.custom_direct_endpoint,
            req.relay_url,
            req.reconnect,
        )
    }

    pub fn mark_agent_seen(&self, host_id: &str, agent_id: &str, seq: u64) {
        self.mark_agent_seen_internal(host_id, agent_id, seq, false);
    }

    fn mark_agent_seen_internal(
        &self,
        host_id: &str,
        agent_id: &str,
        seq: u64,
        authoritative_read_all: bool,
    ) {
        if agent_id.is_empty() || agent_id.starts_with("opt_") {
            return;
        }
        let (host_latest, host_read_seq, host_attention, host_is_running) = self
            .hosts
            .read()
            .ok()
            .and_then(|g| {
                g.get(host_id).and_then(|h| {
                    h.agents.get(agent_id).map(|a| {
                        (
                            a.latest_seq,
                            a.read_seq,
                            a.attention,
                            agent_status_is_foreground_running(&a.status),
                        )
                    })
                })
            })
            .unwrap_or((0, 0, AttentionState::None, false));
        let effective_seq = if seq == 0 {
            host_latest
        } else {
            seq.max(host_latest)
        };
        let has_clearable_attention = matches!(
            host_attention,
            AttentionState::Finished | AttentionState::Error | AttentionState::ManualUnread
        );
        if effective_seq == 0 && !has_clearable_attention && !authoritative_read_all {
            return;
        }

        let mut pref_changed = false;
        let mut had_unread_badge = has_clearable_attention;
        let now_ms = unix_ms_now() as i64;
        if let Ok(mut prefs) = self.thread_prefs.write() {
            let key = (host_id.to_string(), agent_id.to_string());
            let prev = prefs.get(&key).map(|p| p.seen_seq).unwrap_or(0);
            let prev_effective_seen = host_read_seq.max(prev);
            if !host_is_running && host_latest > 0 && host_latest > prev_effective_seen {
                had_unread_badge = true;
            }
            if effective_seq > prev {
                pref_changed = true;
                let entry = prefs.entry(key).or_insert_with(|| ClientThreadPref {
                    host_id: host_id.to_string(),
                    agent_id: agent_id.to_string(),
                    seen_seq: effective_seq,
                    is_pinned: false,
                    pinned_order: 0,
                    updated_at_ms: now_ms,
                });
                entry.seen_seq = entry.seen_seq.max(effective_seq);
                entry.updated_at_ms = entry.updated_at_ms.max(now_ms);
            }
        }
        if pref_changed {
            let _ = self.store.set_client_thread_seen_seq(
                host_id,
                agent_id,
                effective_seq,
                false,
                now_ms,
            );
        }
        let needs_wire =
            authoritative_read_all || effective_seq > host_read_seq || has_clearable_attention;
        let read_req_id = needs_wire.then(Uuid::new_v4);
        let mut cleared_attention = false;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            if effective_seq > ag.read_seq {
                ag.read_seq = effective_seq;
            }
            if ag.attention != AttentionState::None && ag.attention != AttentionState::Permission {
                ag.attention = AttentionState::None;
                cleared_attention = true;
            }
            if let Some(req_id) = read_req_id {
                let guarded_seq = ag.latest_seq.max(effective_seq);
                let prev_guarded = h
                    .pending_read_guards
                    .get(agent_id)
                    .map(|g| g.seen_seq)
                    .unwrap_or(0);
                h.pending_read_guards.insert(
                    agent_id.to_string(),
                    PendingAgentReadGuard {
                        req_id,
                        seen_seq: guarded_seq.max(prev_guarded),
                        set_at: std::time::Instant::now(),
                    },
                );
            }
        }
        if let Some(req_id) = read_req_id {
            // When `authoritative_read_all` (explicit `mark_agent_read` / thread open with seq == 0),
            // pass `seen_seq: None` so the daemon authoritatively advances `read_seq` to its true
            // `latest_seq` and clears `attention_state` even if our cached `host_latest` was behind.
            let wire_seen_seq = if authoritative_read_all || seq == 0 {
                None
            } else {
                (effective_seq > 0).then_some(effective_seq)
            };
            self.dispatch_wire_or_queue(
                host_id,
                WireMessage::MarkAgentRead {
                    request_id: req_id,
                    agent_id: agent_id.to_string(),
                    seen_seq: wire_seen_seq,
                },
            );
        }
        if pref_changed || cleared_attention {
            self.sidebar_mutation_epoch.fetch_add(1, Ordering::Release);
        }
        // Only broadcast FleetChanged/HostChanged when a visible unread/attention badge actually cleared.
        // Quiet cursor advances while streaming an already-viewed active session don't need full sidebar/host reloads.
        if cleared_attention
            || (had_unread_badge && (pref_changed || needs_wire))
            || (!host_is_running && pref_changed)
        {
            self.emit(|revision| CoreNotification::FleetChanged { revision });
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: host_id.to_string(),
            });
        }
    }

    pub fn mark_agent_unread(&self, host_id: &str, agent_id: &str) {
        if agent_id.is_empty() || agent_id.starts_with("opt_") {
            return;
        }
        let now_ms = unix_ms_now() as i64;
        let _ = self
            .store
            .set_client_thread_seen_seq(host_id, agent_id, 0, true, now_ms);
        if let Ok(mut prefs) = self.thread_prefs.write() {
            let key = (host_id.to_string(), agent_id.to_string());
            if let Some(entry) = prefs.get_mut(&key) {
                entry.seen_seq = 0;
                entry.updated_at_ms = now_ms;
            }
        }
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.pending_read_guards.remove(agent_id);
            if let Some(ag) = h.agents.get_mut(agent_id)
                && ag.attention != AttentionState::Permission
            {
                ag.attention = AttentionState::ManualUnread;
            }
        }
        self.dispatch_wire_or_queue(
            host_id,
            WireMessage::MarkAgentUnread {
                request_id: Uuid::new_v4(),
                agent_id: agent_id.to_string(),
            },
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn toggle_pin_agent(&self, host_id: &str, agent_id: &str) -> bool {
        let next_pinned = {
            let prefs = self.thread_prefs.read().ok();
            let was_pinned = prefs
                .as_ref()
                .and_then(|p| p.get(&(host_id.to_string(), agent_id.to_string())))
                .is_some_and(|p| p.is_pinned);
            !was_pinned
        };
        self.set_agent_pinned(host_id, agent_id, next_pinned);
        next_pinned
    }

    pub fn seed_thread_prefs(&self, seeds: Vec<ClientThreadPref>) {
        if seeds.is_empty() {
            return;
        }
        let mut affected_hosts: Vec<String> = Vec::new();
        let mut push_affected_host = |hid: &str| {
            if !hid.is_empty() && !affected_hosts.iter().any(|h| h == hid) {
                affected_hosts.push(hid.to_string());
            }
        };
        let mut prefs_to_persist: Vec<ClientThreadPref> = Vec::new();
        if let Ok(mut prefs) = self.thread_prefs.write() {
            for seed in seeds {
                if seed.host_id.is_empty() || seed.agent_id.is_empty() {
                    continue;
                }
                let key = (seed.host_id.clone(), seed.agent_id.clone());
                if let Some(existing) = prefs.get_mut(&key) {
                    let mut dirty = false;
                    if seed.seen_seq > existing.seen_seq {
                        existing.seen_seq = seed.seen_seq;
                        dirty = true;
                    }
                    if seed.is_pinned && !existing.is_pinned {
                        existing.is_pinned = true;
                        existing.pinned_order = if seed.pinned_order > 0 {
                            seed.pinned_order
                        } else {
                            self.pin_order_seq.fetch_add(1, Ordering::SeqCst) as i64
                        };
                        dirty = true;
                    }
                    if dirty {
                        prefs_to_persist.push(existing.clone());
                        push_affected_host(&seed.host_id);
                    }
                } else {
                    let host_id_owned = seed.host_id.clone();
                    let mut normalized = seed;
                    if normalized.is_pinned && normalized.pinned_order <= 0 {
                        normalized.pinned_order =
                            self.pin_order_seq.fetch_add(1, Ordering::SeqCst) as i64;
                    }
                    prefs_to_persist.push(normalized.clone());
                    prefs.insert(key, normalized);
                    push_affected_host(&host_id_owned);
                }
            }
        }
        for pref in &prefs_to_persist {
            let _ = self.store.upsert_client_thread_pref(pref);
        }
        if !affected_hosts.is_empty() {
            self.emit(|revision| CoreNotification::FleetChanged { revision });
            for hid in affected_hosts {
                self.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: hid.clone(),
                });
            }
        }
    }

    // --- Paseo-Style Multi-Directory Project Management ---

    pub fn upsert_project(
        &self,
        project_id: Option<&str>,
        host_id: &str,
        name: &str,
        directories: Vec<String>,
    ) -> Result<ClientProjectView, ClientCoreError> {
        let clean_dirs: Vec<String> = directories
            .into_iter()
            .filter(|d| !d.trim().is_empty())
            .collect();
        let primary = clean_dirs
            .first()
            .cloned()
            .unwrap_or_else(|| "~".to_string());
        let id = project_id
            .filter(|s| !s.trim().is_empty())
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| {
                let norm_primary = crate::sidebar::normalize_project_path(&primary);
                format!("{host_id}::{norm_primary}")
            });
        let clean_name = if name.trim().is_empty() {
            folder_basename(&primary)
        } else {
            name.trim().to_string()
        };
        let prev_local_del_ts = load_sync_meta_from_store(&self.store)
            .project_deleted_at_ms
            .get(&id)
            .copied()
            .unwrap_or(0);
        let prev_daemon_del_ts = self
            .hosts
            .read()
            .ok()
            .and_then(|g| {
                g.get(host_id)?
                    .host_sync_state
                    .deleted_projects
                    .get(&id)
                    .copied()
            })
            .unwrap_or(0);
        let prev_proj_ts = self
            .projects
            .read()
            .ok()
            .and_then(|g| g.get(&id).map(|p| p.updated_at_ms))
            .unwrap_or(0);
        let now_ms = (unix_ms_now() as i64)
            .max(prev_local_del_ts.saturating_add(1))
            .max(prev_daemon_del_ts.saturating_add(1))
            .max(prev_proj_ts.saturating_add(1));

        let stored = StoredClientProject {
            project_id: id.clone(),
            host_id: host_id.to_string(),
            name: clean_name.clone(),
            directories: if clean_dirs.is_empty() {
                vec![primary]
            } else {
                clean_dirs
            },
            updated_at_ms: now_ms,
        };
        self.store.upsert_client_project(&stored)?;

        let view = ClientProjectView {
            project_id: stored.project_id,
            host_id: stored.host_id,
            name: stored.name,
            directories: stored.directories,
            updated_at_ms: stored.updated_at_ms,
        };
        if let Ok(mut guard) = self.projects.write() {
            guard.insert(id, view.clone());
        }
        self.record_cloud_meta_mutation(|meta| meta.record_project_mutated(&view.project_id));
        let req_id = Uuid::new_v4();
        let wire_project = HostProjectEntry {
            project_id: view.project_id.clone(),
            name: view.name.clone(),
            directories: view.directories.clone(),
            sort_order: 0,
            hidden: false,
            updated_at_ms: view.updated_at_ms,
        };
        if let Ok(mut hosts) = self.hosts.write()
            && let Some(h) = hosts.get_mut(host_id)
        {
            h.pending_project_deletes.remove(&view.project_id);
            if h.session.is_some() {
                h.pending_project_upserts.insert(
                    view.project_id.clone(),
                    PendingProjectUpsertGuard {
                        req_id,
                        project: wire_project.clone(),
                        set_at: std::time::Instant::now(),
                    },
                );
            }
        }
        self.dispatch_wire_or_queue(
            host_id,
            WireMessage::UpsertHostProject {
                request_id: req_id,
                project: wire_project,
            },
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        Ok(view)
    }

    pub fn remove_project(&self, project_id: &str) -> Result<(), ClientCoreError> {
        let (removed_host_id, prev_proj_ts) = self
            .projects
            .read()
            .ok()
            .and_then(|g| {
                g.get(project_id)
                    .map(|p| (Some(p.host_id.clone()), p.updated_at_ms))
            })
            .unwrap_or((None, 0));
        let resolved_host_id = removed_host_id.or_else(|| {
            let (candidate_hid, _) = project_id.split_once("::")?;
            let exists = self
                .hosts
                .read()
                .ok()
                .is_some_and(|g| g.contains_key(candidate_hid));
            exists.then(|| candidate_hid.to_string())
        });
        self.store.delete_client_project(project_id)?;
        let now_ms = (unix_ms_now() as i64).max(prev_proj_ts.saturating_add(1));
        self.record_cloud_meta_mutation(|meta| meta.record_project_deleted(project_id, now_ms));
        if let Ok(mut guard) = self.projects.write() {
            guard.remove(project_id);
        }
        let order_json_to_persist = if let Ok(mut order) = self.project_order.write() {
            let before = order.len();
            order.retain(|k| k != project_id);
            if order.len() != before {
                serde_json::to_string(&*order).ok()
            } else {
                None
            }
        } else {
            None
        };
        if let Some(json) = order_json_to_persist {
            let _ = self.store.set_client_kv("project_order", &json, now_ms);
            self.record_cloud_meta_mutation(|meta| meta.record_project_order_mutated(now_ms));
        }
        if let Some(hid) = resolved_host_id {
            let req_id = Uuid::new_v4();
            if let Ok(mut hosts) = self.hosts.write()
                && let Some(h) = hosts.get_mut(&hid)
            {
                h.pending_project_upserts.remove(project_id);
                if h.session.is_some() {
                    h.pending_project_deletes.insert(
                        project_id.to_string(),
                        PendingProjectDeleteGuard {
                            req_id,
                            deleted_at_ms: now_ms,
                            set_at: std::time::Instant::now(),
                        },
                    );
                }
            }
            self.dispatch_wire_or_queue(
                &hid,
                WireMessage::DeleteHostProject {
                    request_id: req_id,
                    project_id: project_id.to_string(),
                },
            );
        }
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        Ok(())
    }

    pub fn project_order(&self) -> Vec<String> {
        self.project_order
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    /// Persists manual sidebar project order locally and synchronizes each host's slice
    /// to its Orbit Daemon (`SetHostProjectOrder`) so every connected device converges.
    pub fn reorder_projects(
        &self,
        ordered_keys: Vec<String>,
    ) -> Result<Vec<String>, ClientCoreError> {
        let mut deduped: Vec<String> = Vec::with_capacity(ordered_keys.len());
        let mut seen: HashSet<String> = HashSet::new();
        for raw in ordered_keys {
            let clean = raw.trim().to_string();
            if !clean.is_empty() && seen.insert(clean.clone()) {
                deduped.push(clean);
            }
        }
        let now_ms = unix_ms_now() as i64;
        if let Ok(json) = serde_json::to_string(&deduped) {
            self.store.set_client_kv("project_order", &json, now_ms)?;
        }
        self.record_cloud_meta_mutation(|meta| meta.record_project_order_mutated(now_ms));
        if let Ok(mut guard) = self.project_order.write() {
            *guard = deduped.clone();
        }

        // Partition keys by host and push to each host daemon.
        let project_hosts: HashMap<String, String> = self
            .projects
            .read()
            .ok()
            .map(|g| {
                g.iter()
                    .map(|(pid, p)| (pid.clone(), p.host_id.clone()))
                    .collect()
            })
            .unwrap_or_default();
        let known_hosts: Vec<String> = self
            .hosts
            .read()
            .ok()
            .map(|g| g.keys().cloned().collect())
            .unwrap_or_default();

        let mut per_host: HashMap<String, Vec<String>> = HashMap::new();
        for key in &deduped {
            let owner = project_hosts.get(key).cloned().or_else(|| {
                key.split_once("::").and_then(|(prefix, _)| {
                    known_hosts
                        .iter()
                        .find(|hid| hid.as_str() == prefix)
                        .cloned()
                })
            });
            if let Some(hid) = owner {
                per_host.entry(hid).or_default().push(key.clone());
            }
        }
        let current_sort_mode = self.ui_prefs.read().ok().and_then(|g| {
            g.sidebar_sort_mode
                .as_ref()
                .map(|v| v.value.as_str().to_string())
        });
        for (hid, host_keys) in per_host {
            let req_id = Uuid::new_v4();
            if let Ok(mut hosts) = self.hosts.write()
                && let Some(h) = hosts.get_mut(&hid)
                && h.session.is_some()
            {
                h.pending_project_order = Some(PendingProjectOrderGuard {
                    req_id,
                    project_order: host_keys.clone(),
                    set_at: std::time::Instant::now(),
                });
            }
            self.dispatch_wire_or_queue(
                &hid,
                WireMessage::SetHostProjectOrder {
                    request_id: req_id,
                    project_order: host_keys,
                    project_sort_mode: current_sort_mode.clone(),
                },
            );
        }

        self.emit(|revision| CoreNotification::FleetChanged { revision });
        Ok(deduped)
    }

    // --- Host Pairing, 1-Click SSH & Configuration ---

    pub fn pair_host(self: &Arc<Self>, pairing_uri: &str) -> Result<HostCardView, ClientCoreError> {
        self.pair_host_internal(pairing_uri, None)
    }

    pub fn pair_ssh_host_blocking(
        self: &Arc<Self>,
        alias: &str,
        remote_port: Option<u16>,
    ) -> Result<HostCardView, ClientCoreError> {
        let uri =
            bootstrap_ssh_host_and_pair(alias, remote_port).map_err(ClientCoreError::Handshake)?;
        self.pair_host_internal(&uri, Some((alias.to_string(), remote_port)))
    }

    /// Explicitly ensure the local Orbit daemon is running and pair this machine into the fleet.
    pub fn pair_local_host_blocking(self: &Arc<Self>) -> Result<HostCardView, ClientCoreError> {
        self.set_local_host_opted_out(false);
        let uri =
            discover_local_daemon_pairing_uri_checked().map_err(ClientCoreError::Handshake)?;
        self.pair_host_internal(&uri, None)
    }

    fn pair_host_internal(
        self: &Arc<Self>,
        pairing_uri: &str,
        ssh_info: Option<(String, Option<u16>)>,
    ) -> Result<HostCardView, ClientCoreError> {
        let offer = PairingOffer::from_qr_uri(pairing_uri)?;
        let detected_port = extract_ws_port(&offer.direct_endpoints);
        let is_local_daemon = ssh_info.is_none()
            && self
                .effective_local_daemon_identity()
                .is_some_and(|(id, pubkey)| {
                    id == offer.host_id && pubkey == offer.daemon_pubkey_b64
                });
        let (card, stored) = {
            let mut guard = self
                .hosts
                .write()
                .map_err(|_| ClientCoreError::LockPoisoned)?;
            let prev = guard.get(&offer.host_id);
            let ssh_alias = ssh_info
                .as_ref()
                .map(|(a, _)| a.clone())
                .or_else(|| prev.and_then(|h| h.profile.ssh_alias.clone()));
            let offer_label = offer.normalized_label().filter(|lbl| {
                ssh_alias
                    .as_deref()
                    .map(str::trim)
                    .is_none_or(|sa| !sa.eq_ignore_ascii_case(lbl))
            });
            let custom_name = prev
                .and_then(|h| h.profile.custom_name.clone())
                .filter(|s| !s.trim().is_empty())
                .or(offer_label);
            let remote_port = ssh_info
                .as_ref()
                .and_then(|(_, p)| *p)
                .or(detected_port)
                .or_else(|| prev.map(|h| h.profile.remote_daemon_port))
                .unwrap_or(6868);
            let route_mode = prev
                .map(|h| h.profile.route_mode)
                .unwrap_or(HostRouteMode::Auto);
            let custom_direct_endpoint =
                prev.and_then(|h| h.profile.custom_direct_endpoint.clone());
            let mut direct_endpoints: Vec<String> = offer
                .direct_endpoints
                .into_iter()
                .filter(|ep| !orbit_crypto::is_tun_benchmark_endpoint(ep))
                .collect();
            if is_local_daemon {
                let loopback = format!("ws://127.0.0.1:{remote_port}/ws");
                if !direct_endpoints.contains(&loopback) {
                    direct_endpoints.insert(0, loopback);
                }
            } else if should_strip_remote_loopback(
                false,
                ssh_alias.as_deref(),
                route_mode,
                offer.relay_url.as_deref(),
                &direct_endpoints,
            ) {
                direct_endpoints.retain(|ep| !is_loopback_endpoint(ep));
            }

            let pairing_secret_updated_at_ms = match prev {
                Some(h)
                    if h.profile.pairing_secret == offer.pairing_secret
                        && h.profile.pairing_secret_updated_at_ms > 0 =>
                {
                    h.profile.pairing_secret_updated_at_ms
                }
                _ => now_unix_ms(),
            };

            let mesh_participate = prev.map(|h| h.profile.mesh_participate).unwrap_or(true);
            let pairing_secret_changed = prev.is_some_and(|h| {
                !h.profile.pairing_secret.is_empty()
                    && h.profile.pairing_secret != offer.pairing_secret
            });
            let profile = SavedHostProfile {
                host_id: offer.host_id.clone(),
                hostname: offer.hostname,
                custom_name,
                ssh_alias,
                route_mode,
                remote_daemon_port: remote_port,
                custom_direct_endpoint,
                daemon_pubkey_b64: offer.daemon_pubkey_b64,
                direct_endpoints,
                relay_url: offer.relay_url,
                pairing_secret: offer.pairing_secret,
                pairing_secret_updated_at_ms,
                mesh_participate,
                state: HostConnectionState::Disconnected,
            };
            if pairing_secret_changed {
                Self::invalidate_cached_mesh_tokens_issued_by(&self.store, &offer.host_id);
            }
            let entry = guard
                .entry(offer.host_id.clone())
                .or_insert_with(|| HostMemoryState::new(profile.clone()));
            if let Some(abort) = entry.connect_abort.take() {
                abort.abort();
            }
            entry.connect_attempt_gen = entry.connect_attempt_gen.wrapping_add(1);
            entry.connecting_in_flight = false;
            entry.connect_started_at = None;
            entry.profile = profile;
            entry.is_local = is_local_daemon;
            entry.ssh_heal_attempted = false;
            let stored = entry.to_stored_host();
            let fallback_card = entry.to_card();
            let _ = recompute_mesh_labels(&mut guard);
            let card = guard
                .get(&offer.host_id)
                .map(HostMemoryState::to_card)
                .unwrap_or(fallback_card);
            (card, stored)
        };

        self.store.upsert_client_host(&stored)?;
        let now_ms = now_unix_ms();
        self.record_cloud_meta_mutation(|meta| meta.record_host_mutated(&offer.host_id, now_ms));
        if card.mesh_participate {
            Self::clear_mesh_opt_out_tombstone(&self.store, &offer.host_id, now_ms);
        }
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: offer.host_id.clone(),
        });
        self.connect_host_async(offer.host_id);
        self.schedule_cloud_auto_sync(false);
        self.schedule_fleet_mesh_reconcile();
        Ok(card)
    }

    /// Export a valid `orbit://pair/...` URI for a paired host using its real persisted `pairing_secret`.
    pub fn export_host_pairing_uri(&self, host_id: &str) -> Result<String, ClientCoreError> {
        let guard = self
            .hosts
            .read()
            .map_err(|_| ClientCoreError::LockPoisoned)?;
        let h = guard.get(host_id).ok_or(ClientCoreError::Unreachable)?;
        let pairing_secret = if h.is_local {
            crate::desktop_ops::read_local_daemon_pairing_secret()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_else(|| h.profile.pairing_secret.clone())
        } else {
            h.profile.pairing_secret.clone()
        };
        let relay_url = if h.is_local {
            read_local_daemon_relay_url().or_else(|| h.profile.relay_url.clone())
        } else {
            h.profile.relay_url.clone()
        };
        if pairing_secret.trim().is_empty() {
            return Err(ClientCoreError::Handshake(
                "host has no persisted pairing secret — run `orbit pair` on the host and re-pair"
                    .into(),
            ));
        }
        let effective = h.effective_display_name();
        let raw_hostname = h.profile.hostname.trim();
        let label = {
            let clean = effective.trim();
            if !clean.is_empty() && !clean.eq_ignore_ascii_case(raw_hostname) {
                Some(clean.to_string())
            } else {
                None
            }
        };
        let hostname = if raw_hostname.is_empty() {
            effective
        } else {
            h.profile.hostname.clone()
        };
        let offer = PairingOffer {
            host_id: h.profile.host_id.clone(),
            hostname,
            label,
            daemon_pubkey_b64: h.profile.daemon_pubkey_b64.clone(),
            direct_endpoints: h.profile.direct_endpoints.clone(),
            relay_url,
            pairing_secret,
        };
        Ok(offer.to_qr_uri()?)
    }

    pub fn remove_host(&self, host_id: &str) -> Result<(), ClientCoreError> {
        self.store.delete_client_host(host_id)?;
        let now_ms = now_unix_ms();
        self.record_cloud_meta_mutation(|meta| meta.record_host_deleted(host_id, now_ms));
        Self::invalidate_cached_mesh_tokens_for_host(&self.store, host_id);
        let mesh_id = self.active_mesh_id();
        let (peer_sessions, mesh_label_changed_hosts, removed_was_local): (
            Vec<HostSessionHandle>,
            Vec<String>,
            bool,
        ) = {
            let mut guard = self
                .hosts
                .write()
                .map_err(|_| ClientCoreError::LockPoisoned)?;
            let mut was_local = false;
            if let Some(mut removed) = guard.remove(host_id) {
                was_local = removed.is_local;
                if let Some(abort) = removed.connect_abort.take() {
                    abort.abort();
                }
                removed.replace_session(None);
                self.media_server.invalidate_host_media_lanes(host_id);
                fail_pending_host_requests(&mut removed, "Host removed before request completed");
            }
            let changed = recompute_mesh_labels(&mut guard);
            let sessions = guard
                .iter()
                .filter(|(hid, _)| hid.as_str() != host_id)
                .filter_map(|(_, h)| h.session.clone())
                .collect();
            (sessions, changed, was_local)
        };
        if removed_was_local {
            self.set_local_host_opted_out(true);
        }
        if let Ok(mut projs) = self.projects.write() {
            projs.retain(|_, p| p.host_id != host_id);
        }
        if let Ok(mut prefs) = self.thread_prefs.write() {
            prefs.retain(|(h, _), _| h != host_id);
        }
        if let Ok(mut routes) = self.last_route_was_relay.write() {
            routes.remove(host_id);
        }
        if let Ok(mut cache) = self.usage_insights_cache.lock() {
            cache.retain(|(h, _), _| h != host_id);
        }
        let mut removed_map = HashMap::new();
        removed_map.insert(host_id.to_string(), now_ms);
        let suppress_deletes = !self.cloud_initial_pull_done.load(Ordering::SeqCst)
            && crate::cloud_sync::load_sync_config_from_store(&self.store).is_signed_in();
        for session in peer_sessions {
            let mid = mesh_id.clone();
            let rm_hid = host_id.to_string();
            let rm_payload = if suppress_deletes {
                HashMap::new()
            } else {
                removed_map.clone()
            };
            self.runtime.spawn(async move {
                let _ = session
                    .send_wire(WireMessage::RevokeMeshToken {
                        request_id: Uuid::new_v4(),
                        token_id: None,
                        mesh_id: Some(mid.clone()),
                        peer_host_id: Some(rm_hid),
                    })
                    .await;
                if !rm_payload.is_empty() {
                    let _ = session
                        .send_wire(WireMessage::SyncMeshMembers {
                            request_id: Uuid::new_v4(),
                            mesh_id: mid,
                            members: Vec::new(),
                            removed_hosts: rm_payload,
                        })
                        .await;
                }
            });
        }
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        for changed_hid in mesh_label_changed_hosts {
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: changed_hid,
            });
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_host_config(
        self: &Arc<Self>,
        host_id: &str,
        custom_name: Option<String>,
        route_mode: Option<HostRouteMode>,
        ssh_alias: Option<String>,
        remote_daemon_port: Option<u16>,
        custom_direct_endpoint: Option<String>,
        raw_relay_url: Option<String>,
        reconnect: bool,
    ) -> Result<HostCardView, ClientCoreError> {
        let (card, stored, relay_changed, new_relay) = {
            let mut guard = self
                .hosts
                .write()
                .map_err(|_| ClientCoreError::LockPoisoned)?;
            let h = guard.get_mut(host_id).ok_or(ClientCoreError::Unreachable)?;
            let prev_relay = h.profile.relay_url.clone();

            if let Some(cn) = custom_name {
                let had_custom_name = h
                    .profile
                    .custom_name
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty());
                let t = cn.trim();
                h.profile.custom_name = if t.is_empty() {
                    if had_custom_name {
                        h.mesh_label = None;
                    }
                    None
                } else {
                    Some(t.to_string())
                };
            }
            if let Some(rm) = route_mode {
                h.profile.route_mode = rm;
            }
            if reconnect {
                // Tear down active transport immediately when reconfiguring route mode / endpoints
                // so a DirectOnly switch never lingers on a previously dialed Relay session, and
                // clear session-bound capabilities & generation so no pre-Welcome flush can leak.
                if let Some(abort) = h.connect_abort.take() {
                    abort.abort();
                }
                h.connect_attempt_gen = h.connect_attempt_gen.wrapping_add(1);
                h.replace_session(None);
                h.rebinding_drop_slots.clear();
                h.pending_workspace_scripts_requests.clear();
                h.applied_workspace_scripts_request_ids.clear();
                h.supports_safe_queue_flush = false;
                h.board_cas_supported = false;
                h.supports_media_preview = false;
                self.media_server.invalidate_host_media_lanes(host_id);
                reset_host_composer_draft_session_state(h);
                h.session_gen = h.session_gen.wrapping_add(1);
                let _ = h.session_gen_tx.send(h.session_gen);
                h.connecting_in_flight = false;
                h.connect_started_at = None;
                h.reconnect_scheduled = false;
                fail_pending_host_requests(h, "Host reconfiguring route before request completed");
                h.profile.state = if matches!(h.profile.route_mode, HostRouteMode::DirectOnly) {
                    HostConnectionState::ConnectingDirect
                } else {
                    HostConnectionState::Disconnected
                };
            }
            if let Some(sa) = ssh_alias {
                let t = sa.trim();
                h.profile.ssh_alias = if t.is_empty() {
                    None
                } else {
                    Some(t.to_string())
                };
            }
            if let Some(port) = remote_daemon_port.filter(|p| *p > 0) {
                h.profile.remote_daemon_port = port;
            }
            if let Some(ep) = custom_direct_endpoint {
                let t = ep.trim();
                h.profile.custom_direct_endpoint = if t.is_empty() {
                    None
                } else if t.starts_with("ws://") || t.starts_with("wss://") {
                    Some(t.to_string())
                } else {
                    Some(format!("ws://{t}"))
                };
            }
            if let Some(ref relay) = raw_relay_url {
                h.profile.relay_url = normalize_relay_input(Some(relay));
            }
            let relay_changed = raw_relay_url.is_some() && h.profile.relay_url != prev_relay;
            let new_relay = h.profile.relay_url.clone();
            if relay_changed {
                h.pending_relay_override = true;
            }
            h.ssh_heal_attempted = false;
            (h.to_card(), h.to_stored_host(), relay_changed, new_relay)
        };

        self.store.upsert_client_host(&stored)?;
        let now_ms = now_unix_ms();
        self.record_cloud_meta_mutation(|meta| meta.record_host_mutated(host_id, now_ms));
        if relay_changed {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::ConfigureHostRelay {
                    request_id: Uuid::new_v4(),
                    relay_url: new_relay,
                },
            );
        }
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        if reconnect {
            if let Ok(mut routes) = self.last_route_was_relay.write() {
                routes.remove(host_id);
            }
            self.connect_host_async_with_options(host_id.to_string(), true);
        }
        self.schedule_cloud_auto_sync(false);
        self.schedule_fleet_mesh_reconcile();
        Ok(card)
    }

    pub fn update_host_relay(
        self: &Arc<Self>,
        host_id: &str,
        raw_relay_url: Option<&str>,
    ) -> Result<(), ClientCoreError> {
        let should_reconnect = self
            .hosts
            .read()
            .ok()
            .and_then(|g| {
                g.get(host_id).map(|h| {
                    h.session.is_none() || h.profile.route_mode == HostRouteMode::RelayOnly
                })
            })
            .unwrap_or(true);
        let _ = self.update_host_config(
            host_id,
            None,
            None,
            None,
            None,
            None,
            Some(raw_relay_url.unwrap_or("").to_string()),
            should_reconnect,
        )?;
        Ok(())
    }

    pub fn apply_relay_to_fleet(
        self: &Arc<Self>,
        raw_relay_url: &str,
    ) -> Result<u32, ClientCoreError> {
        let trimmed = raw_relay_url.trim();
        let new_relay = if trimmed.is_empty() {
            None
        } else {
            Some(normalize_relay_input(Some(trimmed)).ok_or_else(|| {
                ClientCoreError::Transport(format!("Invalid relay URL: {trimmed}"))
            })?)
        };

        let updates: Vec<(String, StoredHostProfile, bool, bool)> = {
            let mut guard = self
                .hosts
                .write()
                .map_err(|_| ClientCoreError::LockPoisoned)?;
            let mut items = Vec::with_capacity(guard.len());
            for (host_id, h) in guard.iter_mut() {
                if h.profile.relay_url != new_relay {
                    h.pending_relay_override = true;
                }
                h.profile.relay_url = new_relay.clone();
                h.ssh_heal_attempted = false;
                let is_online = h.session.is_some();
                let should_reconnect =
                    !is_online || h.profile.route_mode == HostRouteMode::RelayOnly;
                items.push((
                    host_id.clone(),
                    h.to_stored_host(),
                    should_reconnect,
                    is_online,
                ));
            }
            items
        };

        let now_ms = now_unix_ms();
        let mut net = load_fleet_network_from_store(&self.store).unwrap_or_default();
        let prev_primary = net.primary_relay_url.clone();
        net.primary_relay_url = new_relay.clone();
        if let Some(ref relay) = new_relay {
            net.primary_relay_cleared_at_ms = 0;
            let mut next_relays = vec![relay.clone()];
            if let Some(prev) = prev_primary
                && prev != *relay
                && !is_legacy_ssh_relay_without_ft(&prev)
            {
                next_relays.push(prev);
            }
            net.relay_urls = next_relays;
        } else {
            net.primary_relay_host_id = None;
            net.relay_urls.clear();
            net.primary_relay_cleared_at_ms = now_ms;
        }
        net.updated_at_ms = now_ms;
        let _ = save_fleet_network_to_store(&self.store, &net);

        let count = updates.len() as u32;
        let mut has_online_hosts = false;
        for (host_id, stored, should_reconnect, is_online) in updates {
            self.store.upsert_client_host(&stored)?;
            self.record_cloud_meta_mutation(|meta| meta.record_host_mutated(&host_id, now_ms));
            self.dispatch_wire_queued(
                &host_id,
                WireMessage::ConfigureHostRelay {
                    request_id: Uuid::new_v4(),
                    relay_url: new_relay.clone(),
                },
            );
            if is_online {
                has_online_hosts = true;
            }
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: host_id.clone(),
            });
            if should_reconnect {
                self.connect_host_async_with_options(host_id, true);
            }
        }
        if has_online_hosts {
            self.schedule_fleet_mesh_reconcile();
        }
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.schedule_cloud_auto_sync(false);
        Ok(count)
    }

    fn parse_semver_triplet(raw: &str) -> Option<(u32, u32, u32)> {
        let cleaned = raw.trim().trim_start_matches(['v', 'V']);
        let core = cleaned.split(['-', '+']).next()?.trim();
        if core.is_empty() {
            return None;
        }
        let mut parts = core.split('.');
        let maj = parts.next()?.parse::<u32>().ok()?;
        let min = parts.next()?.parse::<u32>().ok()?;
        let patch = parts.next()?.parse::<u32>().ok()?;
        Some((maj, min, patch))
    }

    pub fn is_local_host(&self, host_id: &str) -> bool {
        self.hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).map(|h| h.is_local))
            .unwrap_or(false)
    }

    fn resolve_non_root_local_dir(
        raw: &str,
        canon_home: Option<&std::path::Path>,
    ) -> Option<std::path::PathBuf> {
        let t = raw.trim();
        if t.is_empty() || t == "~" {
            return None;
        }
        let expanded = if let Some(rest) = t.strip_prefix("~/").or_else(|| t.strip_prefix(r"~\")) {
            crate::desktop_ops::resolve_user_home()?.join(rest)
        } else {
            std::path::PathBuf::from(t)
        };
        let canon = std::fs::canonicalize(&expanded).ok()?;
        if !canon.is_dir() || canon.parent().is_none() {
            return None;
        }
        if canon_home.is_some_and(|home| canon == home) {
            return None;
        }
        Some(canon)
    }

    /// Collect all canonicalized registered/discovered project roots on `host_id` when local.
    pub fn collect_registered_local_roots(&self, host_id: &str) -> Vec<std::path::PathBuf> {
        let canon_home =
            crate::desktop_ops::resolve_user_home().and_then(|h| std::fs::canonicalize(h).ok());
        let mut raw_roots: Vec<String> = Vec::new();
        if let Ok(hosts) = self.hosts.read() {
            let Some(h) = hosts.get(host_id) else {
                return Vec::new();
            };
            if !h.is_local {
                return Vec::new();
            }
            for ws in &h.workspaces {
                raw_roots.push(ws.cwd.clone());
                if let Some(src) = ws.source_cwd.as_ref() {
                    raw_roots.push(src.clone());
                }
                if let Some(root) = ws.project_root.as_ref() {
                    raw_roots.push(root.clone());
                }
            }
            for ag in h.agents.values() {
                raw_roots.push(ag.cwd.clone());
            }
            for proj in &h.discovered_projects {
                raw_roots.push(proj.path.clone());
            }
        } else {
            return Vec::new();
        }
        if let Ok(projects) = self.projects.read() {
            for proj in projects.values() {
                if proj.host_id == host_id {
                    raw_roots.extend(proj.directories.iter().cloned());
                }
            }
        }
        let mut out = Vec::new();
        for raw in raw_roots {
            if let Some(canon) = Self::resolve_non_root_local_dir(&raw, canon_home.as_deref())
                && !out.contains(&canon)
            {
                out.push(canon);
            }
        }
        out
    }

    /// Verify that `cwd` resolves to (or inside) a registered workspace, agent `cwd`,
    /// discovered project root, or sidebar project directory on the given local host.
    /// Rejects unregistered roots, `"~"`, `$HOME`, and filesystem root `"/"`.
    pub fn is_registered_local_cwd(&self, host_id: &str, cwd: &str) -> bool {
        let canon_home =
            crate::desktop_ops::resolve_user_home().and_then(|h| std::fs::canonicalize(h).ok());
        let Some(canon_cwd) = Self::resolve_non_root_local_dir(cwd, canon_home.as_deref()) else {
            return false;
        };
        self.collect_registered_local_roots(host_id)
            .into_iter()
            .any(|canon_root| canon_cwd == canon_root || canon_cwd.starts_with(&canon_root))
    }

    /// Resolve a safe registered local `cwd` for `open_local_file_externally`:
    /// uses `cwd` when registered, or resolves an absolute/`~/` target path against this local
    /// host's registered roots so files opened from `"~"` (e.g., Personal Agent) or sibling
    /// registered projects work safely without opening arbitrary host files.
    pub fn resolve_registered_local_cwd_for_external_open(
        &self,
        host_id: &str,
        cwd: &str,
        raw_path: &str,
    ) -> Option<String> {
        if self.is_registered_local_cwd(host_id, cwd) {
            return Some(cwd.to_string());
        }
        let trimmed = raw_path.trim();
        let candidate = if let Some(rest) = trimmed
            .strip_prefix("~/")
            .or_else(|| trimmed.strip_prefix(r"~\"))
        {
            crate::desktop_ops::resolve_user_home()?.join(rest)
        } else {
            let p = std::path::Path::new(trimmed);
            if !p.is_absolute() {
                return None;
            }
            p.to_path_buf()
        };
        if candidate
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
        {
            return None;
        }
        let canonical_target = std::fs::canonicalize(&candidate).ok()?;
        if canonical_target.components().any(|c| {
            matches!(
                c,
                std::path::Component::Normal(seg)
                    if seg.to_string_lossy().eq_ignore_ascii_case(".git")
            )
        }) {
            return None;
        }
        let canon_orbit_home = crate::desktop_ops::resolve_orbit_home_dir()
            .and_then(|oh| std::fs::canonicalize(oh).ok());
        for root in self.collect_registered_local_roots(host_id) {
            if canon_orbit_home.as_ref().is_some_and(|oh| root == *oh) {
                continue;
            }
            if canonical_target.starts_with(&root) {
                return Some(root.to_string_lossy().to_string());
            }
        }
        None
    }

    pub async fn set_project_hooks_trust_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: String,
        trusted: bool,
    ) -> Result<LifecycleHooksSnapshotView, String> {
        self.dispatch_lifecycle_hooks_snapshot_on_host(
            host_id.to_string(),
            move |request_id| WireMessage::SetProjectHooksTrust {
                request_id,
                cwd,
                trusted,
            },
            "update project hooks trust",
        )
        .await
    }

    /// Dispatches a blocking mobile bridge job onto `OrbitAppCore`'s Tokio `spawn_blocking` pool
    /// (already configured with `MOBILE_MIN_STACK_BYTES` 2 MiB stacks), freeing host N-API/libuv
    /// worker pools and avoiding per-RPC OS thread creation.
    pub fn spawn_mobile_blocking<F>(&self, job: F)
    where
        F: FnOnce() + Send + 'static,
    {
        self.runtime.spawn_blocking(move || {
            let _guard = MobileLargeStackPoolGuard::enter();
            job();
        });
    }

    /// Drive a mobile bridge RPC on the application's Tokio runtime safely even if invoked
    /// re-entrantly from a Tokio worker thread (e.g. inside `CoreEventSubscriber::on_notification`)
    /// or from a 512 KB iOS/Android/HarmonyOS secondary thread.
    pub fn run_mobile_rpc<F>(&self, rpc: F) -> F::Output
    where
        F: std::future::Future + Send,
        F::Output: Send,
    {
        // Pooled `spawn_mobile_blocking` threads already own a 2 MiB stack and are blocking-pool
        // threads where `Handle::block_on` is legal and zero-cost (no per-RPC OS thread spawn).
        if IN_MOBILE_LARGE_STACK_POOL.with(std::cell::Cell::get) {
            return self.runtime.block_on(rpc);
        }
        let on_tokio = tokio::runtime::Handle::try_current().is_ok();
        // Swift / GCD secondary threads on macOS and iOS default to 512 KiB stacks, just like
        // Android/HarmonyOS threads, so poll heavy RPC futures on a 2 MiB thread unless already
        // executing inside the reusable `IN_MOBILE_LARGE_STACK_POOL`.
        let needs_large_stack = cfg!(any(
            target_os = "macos",
            target_os = "ios",
            target_os = "android",
            target_env = "ohos"
        ));
        if on_tokio || needs_large_stack {
            let rpc_slot = Mutex::new(Some(rpc));
            let rpc_ref = &rpc_slot;
            let spawned = std::thread::scope(|scope| {
                match std::thread::Builder::new()
                    .name("orbit-mobile-rpc".to_string())
                    .stack_size(MOBILE_MIN_STACK_BYTES)
                    .spawn_scoped(scope, move || {
                        let fut = rpc_ref.lock().unwrap_or_else(|p| p.into_inner()).take();
                        fut.map(|f| self.runtime.block_on(f))
                    }) {
                    Ok(handle) => handle
                        .join()
                        .unwrap_or_else(|payload| std::panic::resume_unwind(payload)),
                    Err(err) => {
                        tracing::error!(error = %err, "failed to spawn orbit-mobile-rpc thread");
                        None
                    }
                }
            });
            if let Some(res) = spawned {
                return res;
            }
            let Some(fut) = rpc_slot.into_inner().unwrap_or_else(|p| p.into_inner()) else {
                unreachable!("mobile RPC future missing after failed thread spawn");
            };
            return self.runtime.block_on(fut);
        }
        self.runtime.block_on(rpc)
    }

    /// Drive a `'static` bridge RPC directly on `OrbitAppCore`'s existing `2 MiB`-stack
    /// multi-thread Tokio runtime without spawning a transient OS thread per call.
    /// Returns `Err` cleanly (never panicking across FFI) if the Tokio runtime shuts down mid-RPC.
    pub fn try_run_mobile_rpc_static<F>(&self, rpc: F) -> Result<F::Output, String>
    where
        F: std::future::Future + Send + 'static,
        F::Output: Send + 'static,
    {
        if IN_MOBILE_LARGE_STACK_POOL.with(std::cell::Cell::get) {
            return Ok(self.runtime.block_on(rpc));
        }
        let on_tokio = tokio::runtime::Handle::try_current().is_ok();
        if !on_tokio {
            let (tx, rx) = std::sync::mpsc::sync_channel(1);
            self.runtime.spawn(async move {
                let _ = tx.send(rpc.await);
            });
            return rx.recv().map_err(|_| "Tokio runtime shut down".to_string());
        }
        Ok(self.run_mobile_rpc(rpc))
    }

    /// Poll a lightweight, bounded-stack future (such as `TerminalBinaryReceiver::recv_chunk` +
    /// timeout) directly on the calling non-Tokio thread without spawning an OS thread per chunk.
    /// Rejects calls made from inside a Tokio runtime worker to prevent worker starvation.
    pub fn block_on_shallow<F>(&self, fut: F) -> Result<F::Output, &'static str>
    where
        F: std::future::Future,
    {
        if tokio::runtime::Handle::try_current().is_ok() {
            return Err("cannot block on shallow wait from inside a Tokio worker thread");
        }
        Ok(self.runtime.block_on(fut))
    }

    pub async fn get_session_usage(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<orbit_protocol::SessionUsage, String> {
        let session = self.require_online_session(host_id)?;
        let id = Uuid::new_v4();
        let mut events = session.subscribe();
        tokio::time::timeout(Duration::from_secs(15), async {
            session
                .send_wire(WireMessage::GetSessionUsage {
                    request_id: id,
                    agent_id: agent_id.to_string(),
                })
                .await
                .map_err(|e| e.to_string())?;
            loop {
                match events.recv().await.map_err(|e| e.to_string())? {
                    ClientInboundEvent::Wire(WireMessage::SessionUsageResponse {
                        request_id,
                        usage,
                    }) if request_id == id && usage.agent_id == agent_id => return Ok(usage),
                    ClientInboundEvent::Wire(WireMessage::RpcError {
                        request_id: Some(request_id),
                        message,
                        ..
                    }) if request_id == id => return Err(message),
                    ClientInboundEvent::Disconnected => return Err("host disconnected".into()),
                    _ => {}
                }
            }
        })
        .await
        .map_err(|_| "session usage request timed out".to_owned())?
    }
}

fn parse_session_mode_str(raw: &str) -> Option<SessionMode> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "default" => Some(SessionMode::Default),
        "auto" => Some(SessionMode::Auto),
        "accept_edits" | "acceptedits" => Some(SessionMode::AcceptEdits),
        "full_access" | "fullaccess" => Some(SessionMode::FullAccess),
        _ => None,
    }
}

fn unix_ms_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn folder_basename(path: &str) -> String {
    let clean = path.trim_end_matches(['/', '\\']);
    if clean.is_empty()
        || clean == "~"
        || (clean.len() == 2
            && clean.as_bytes()[0].is_ascii_alphabetic()
            && clean.as_bytes()[1] == b':')
    {
        return "Home".to_string();
    }
    clean
        .rsplit(['/', '\\'])
        .next()
        .filter(|s| !s.is_empty())
        .unwrap_or(clean)
        .to_string()
}

/// Records an RPC error against an agent in memory, injecting a client-local error `Notice`
/// (with `seq == 0` so daemon `latest_seq` cursors are never skewed) and optionally resetting
/// an optimistic `Running` status back to `AgentStatus::Error`.
fn record_agent_rpc_error(
    state: &mut HostMemoryState,
    agent_id: &str,
    status_message: &str,
    notice_message: String,
    reset_status: bool,
) {
    if reset_status && let Some(ag) = state.agents.get_mut(agent_id) {
        ag.status = AgentStatus::Error {
            message: status_message.to_string(),
            recoverable: true,
        };
    }
    let list = state.timelines.entry(agent_id.to_string()).or_default();
    let idx = list.len();
    list.push(TimelineEvent {
        seq: 0,
        epoch: 1,
        agent_id: agent_id.to_string(),
        turn_id: None,
        timestamp: Utc::now(),
        payload: TimelinePayload::Notice {
            level: "error".into(),
            message: notice_message,
        },
    });
    state.mark_stage_dirty(agent_id, idx, false);
    state.mark_stage_meta_dirty(agent_id);
}

fn agent_status_is_active_for_subagent(status: &AgentStatus) -> bool {
    status.is_foreground_busy()
        || matches!(
            status,
            AgentStatus::Initializing | AgentStatus::AwaitingPermission { .. }
        )
}

fn mark_and_collect_ancestor_chain(
    hosts: &mut HashMap<String, HostMemoryState>,
    seeds: Vec<(String, String)>,
) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::new();
    for seed in seeds {
        let mut visited: HashSet<(String, String)> = HashSet::new();
        let mut cur = seed;
        for _ in 0..crate::subagents::MAX_SUBAGENT_LINEAGE_DEPTH {
            if !visited.insert(cur.clone()) {
                break;
            }
            if !out.iter().any(|(eh, ep)| eh == &cur.0 && ep == &cur.1) {
                if let Some(pstate) = hosts.get_mut(&cur.0) {
                    pstate.mark_stage_meta_dirty(&cur.1);
                }
                out.push(cur.clone());
            }
            let next = hosts
                .get(&cur.0)
                .and_then(|hs| hs.agents.get(&cur.1))
                .filter(|ag| ag.archived_at.is_none())
                .and_then(|ag| {
                    let pid = ag
                        .parent_agent_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())?;
                    let ph = ag
                        .parent_host_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or(cur.0.as_str());
                    Some((ph.to_string(), pid.to_string()))
                });
            match next {
                Some(parent_key) => cur = parent_key,
                None => break,
            }
        }
    }
    out
}

fn parent_allows_running_provider_subagents(
    state: &HostMemoryState,
    parent_agent_id: &str,
) -> bool {
    state.agents.get(parent_agent_id).is_none_or(|ag| {
        ag.archived_at.is_none()
            && !matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
    })
}

fn managed_subagent_is_in_flight(
    ag: &AgentSummary,
    armed_timers: &HashSet<String>,
    active_goals: &HashSet<String>,
) -> bool {
    if ag.archived_at.is_some()
        || matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
    {
        return false;
    }
    agent_status_is_active_for_subagent(&ag.status)
        || ag.status.is_waiting()
        || ag.has_pending_async_work
        || armed_timers.contains(&ag.agent_id)
        || active_goals.contains(&ag.agent_id)
}

fn collect_parents_with_running_subagents(
    hosts: &HashMap<String, HostMemoryState>,
) -> HashSet<(String, String)> {
    let mut active_parents: HashSet<(String, String)> = HashSet::new();
    let mut parent_by_agent: HashMap<(String, String), (String, String)> = HashMap::new();
    for (child_host_id, host_state) in hosts {
        let armed_timers = collect_agents_with_armed_timers(host_state);
        let active_goals = collect_agents_with_active_goals(host_state);
        for ag in host_state.agents.values() {
            if ag.archived_at.is_some() {
                continue;
            }
            if let Some(parent_id) = ag
                .parent_agent_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let target_host = ag
                    .parent_host_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(child_host_id.as_str());
                parent_by_agent.insert(
                    (child_host_id.clone(), ag.agent_id.clone()),
                    (target_host.to_string(), parent_id.to_string()),
                );
                if managed_subagent_is_in_flight(ag, &armed_timers, &active_goals) {
                    active_parents.insert((target_host.to_string(), parent_id.to_string()));
                }
            }
        }
        for (parent_agent_id, subs) in &host_state.provider_subagents {
            if parent_allows_running_provider_subagents(host_state, parent_agent_id)
                && subs
                    .iter()
                    .any(|ps| ps.status == orbit_protocol::ProviderSubagentStatus::Running)
            {
                active_parents.insert((child_host_id.clone(), parent_agent_id.clone()));
            }
        }
    }
    crate::subagents::propagate_active_ancestors(active_parents, &parent_by_agent)
        .into_iter()
        .filter(|(p_host, p_id)| {
            hosts
                .get(p_host)
                .and_then(|hs| hs.agents.get(p_id))
                .is_none_or(|ag| ag.archived_at.is_none())
        })
        .collect()
}

fn ancestor_chain_reaches_target(
    hosts: &HashMap<String, HostMemoryState>,
    start_host_id: &str,
    start_agent_id: &str,
    target_host_id: &str,
    target_agent_id: &str,
) -> bool {
    let mut cur_host = start_host_id;
    let mut cur_agent = start_agent_id;
    for _ in 0..crate::subagents::MAX_SUBAGENT_LINEAGE_DEPTH {
        if cur_host == target_host_id && cur_agent == target_agent_id {
            return true;
        }
        let Some(hs) = hosts.get(cur_host) else {
            return false;
        };
        let Some(ag) = hs.agents.get(cur_agent) else {
            return false;
        };
        if ag.archived_at.is_some() {
            return false;
        }
        let Some(parent_id) = ag
            .parent_agent_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            return false;
        };
        let parent_host = ag
            .parent_host_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(cur_host);
        if parent_host == cur_host && parent_id == cur_agent {
            return false;
        }
        cur_host = parent_host;
        cur_agent = parent_id;
    }
    false
}

fn agent_has_running_subagents(
    hosts: &HashMap<String, HostMemoryState>,
    parent_host_id: &str,
    parent_agent_id: &str,
) -> bool {
    if let Some(target_host) = hosts.get(parent_host_id) {
        if target_host
            .agents
            .get(parent_agent_id)
            .is_some_and(|ag| ag.archived_at.is_some())
        {
            return false;
        }
        // O(1) zero-allocation check for direct running provider subagents.
        if parent_allows_running_provider_subagents(target_host, parent_agent_id)
            && target_host
                .provider_subagents
                .get(parent_agent_id)
                .is_some_and(|subs| {
                    subs.iter()
                        .any(|ps| ps.status == orbit_protocol::ProviderSubagentStatus::Running)
                })
        {
            return true;
        }
    }

    // Zero-allocation scan across hosts: only walk ancestor chains for genuinely in-flight
    // children or agents with running provider subagents (0 HashMap/HashSet/String clones).
    for (child_host_id, host_state) in hosts {
        for ag in host_state.agents.values() {
            if ag.archived_at.is_some() {
                continue;
            }
            let Some(direct_parent_id) = ag
                .parent_agent_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let is_in_flight = agent_status_is_active_for_subagent(&ag.status)
                || ag.status.is_waiting()
                || ag.has_pending_async_work
                || agent_has_armed_timer(host_state, &ag.agent_id)
                || agent_has_active_goal(host_state, &ag.agent_id);
            if !is_in_flight {
                continue;
            }
            let direct_parent_host = ag
                .parent_host_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(child_host_id.as_str());
            if ancestor_chain_reaches_target(
                hosts,
                direct_parent_host,
                direct_parent_id,
                parent_host_id,
                parent_agent_id,
            ) {
                return true;
            }
        }
        for (prov_parent_id, subs) in &host_state.provider_subagents {
            if child_host_id == parent_host_id && prov_parent_id == parent_agent_id {
                continue;
            }
            if !parent_allows_running_provider_subagents(host_state, prov_parent_id)
                || !subs
                    .iter()
                    .any(|ps| ps.status == orbit_protocol::ProviderSubagentStatus::Running)
            {
                continue;
            }
            if ancestor_chain_reaches_target(
                hosts,
                child_host_id,
                prov_parent_id,
                parent_host_id,
                parent_agent_id,
            ) {
                return true;
            }
        }
    }
    false
}

fn host_agent_has_running_subagents(state: &HostMemoryState, parent_agent_id: &str) -> bool {
    if state
        .agents
        .get(parent_agent_id)
        .is_some_and(|ag| ag.archived_at.is_some())
    {
        return false;
    }
    let host_id = &state.profile.host_id;
    let armed_timers = collect_agents_with_armed_timers(state);
    let active_goals = collect_agents_with_active_goals(state);
    let mut active_parents: HashSet<(String, String)> = HashSet::new();
    let mut parent_by_agent: HashMap<(String, String), (String, String)> = HashMap::new();
    for ag in state.agents.values() {
        if ag.archived_at.is_some() {
            continue;
        }
        if let Some(pid) = ag
            .parent_agent_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let target_host = ag
                .parent_host_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(host_id.as_str());
            parent_by_agent.insert(
                (host_id.clone(), ag.agent_id.clone()),
                (target_host.to_string(), pid.to_string()),
            );
            if managed_subagent_is_in_flight(ag, &armed_timers, &active_goals) {
                active_parents.insert((target_host.to_string(), pid.to_string()));
            }
        }
    }
    for (pid, subs) in &state.provider_subagents {
        if parent_allows_running_provider_subagents(state, pid)
            && subs
                .iter()
                .any(|ps| ps.status == orbit_protocol::ProviderSubagentStatus::Running)
        {
            active_parents.insert((host_id.clone(), pid.clone()));
        }
    }
    crate::subagents::propagate_active_ancestors(active_parents, &parent_by_agent)
        .contains(&(host_id.clone(), parent_agent_id.to_string()))
}

fn agent_has_armed_timer(state: &HostMemoryState, agent_id: &str) -> bool {
    if state
        .agents
        .get(agent_id)
        .is_some_and(|ag| ag.archived_at.is_some() || matches!(ag.status, AgentStatus::Closed))
    {
        return false;
    }
    state
        .conditional_timers
        .iter()
        .any(|t| t.agent_id == agent_id && t.state.is_armed())
}

fn collect_agents_with_armed_timers(state: &HostMemoryState) -> HashSet<String> {
    state
        .conditional_timers
        .iter()
        .filter(|t| {
            t.state.is_armed()
                && state.agents.get(&t.agent_id).is_none_or(|ag| {
                    ag.archived_at.is_none() && !matches!(ag.status, AgentStatus::Closed)
                })
        })
        .map(|t| t.agent_id.clone())
        .collect()
}

fn annotate_agent_card_queue_state(card: &mut AgentCardView, h: &HostMemoryState) {
    let pending_adds = h.pending_queue_adds.get(&card.agent_id);
    let optimistic_ids = h.optimistic_queue_add_ids.get(&card.agent_id);
    if pending_adds.is_some_and(|adds| !adds.is_empty())
        || optimistic_ids.is_some_and(|ids| !ids.is_empty())
    {
        for q in &mut card.queued_prompts {
            let in_pending = pending_adds
                .is_some_and(|adds| adds.iter().any(|(_, pq)| pq.queue_id == q.queue_id));
            let in_opt = optimistic_ids.is_some_and(|ids| ids.contains(&q.queue_id));
            if in_pending || in_opt {
                q.is_optimistic = true;
            }
        }
    }
    if let Some(rejs) = h.rejected_queue_add_ids.get(&card.agent_id)
        && !rejs.is_empty()
    {
        card.rejected_queue_ids = rejs.clone();
    }
}

fn agent_has_active_goal(state: &HostMemoryState, agent_id: &str) -> bool {
    let eligible = state.agents.get(agent_id).is_some_and(|ag| {
        ag.archived_at.is_none()
            && !matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
    });
    if !eligible {
        return false;
    }
    state.goal_runs.iter().any(|g| {
        g.agent_id == agent_id
            && matches!(
                g.status,
                orbit_protocol::GoalStatus::Running | orbit_protocol::GoalStatus::Verifying
            )
    })
}

fn collect_agents_with_active_goals(state: &HostMemoryState) -> HashSet<String> {
    state
        .goal_runs
        .iter()
        .filter(|g| {
            matches!(
                g.status,
                orbit_protocol::GoalStatus::Running | orbit_protocol::GoalStatus::Verifying
            )
        })
        .filter(|g| {
            state.agents.get(&g.agent_id).is_some_and(|ag| {
                ag.archived_at.is_none()
                    && !matches!(ag.status, AgentStatus::Closed | AgentStatus::Error { .. })
            })
        })
        .map(|g| g.agent_id.clone())
        .collect()
}

fn agent_to_card_view(a: &AgentSummary, pref: Option<&ClientThreadPref>) -> AgentCardView {
    agent_to_card_view_with_async_state(a, pref, false, false, false)
}

#[cfg(test)]
fn agent_to_card_view_with_timers(
    a: &AgentSummary,
    pref: Option<&ClientThreadPref>,
    has_running_subagents: bool,
    has_armed_conditional_timer: bool,
) -> AgentCardView {
    agent_to_card_view_with_async_state(
        a,
        pref,
        has_running_subagents,
        has_armed_conditional_timer,
        false,
    )
}

fn agent_to_card_view_with_async_state(
    a: &AgentSummary,
    pref: Option<&ClientThreadPref>,
    has_running_subagents: bool,
    has_armed_conditional_timer: bool,
    has_active_goal: bool,
) -> AgentCardView {
    project_agent_card(
        a,
        pref.map_or(0, |p| p.seen_seq),
        pref.is_some_and(|p| p.is_pinned),
        has_running_subagents,
        has_armed_conditional_timer,
        has_active_goal,
    )
}

fn default_client_models_map() -> HashMap<ProviderKind, Vec<ModelOption>> {
    let mut m = HashMap::new();
    m.insert(
        ProviderKind::Antigravity,
        vec![
            ModelOption {
                id: "gemini-4-carbon-high".into(),
                label: "Gemini 4 Carbon (High)".into(),
                description: Some("Flagship deep reasoning and multi-step orchestration".into()),
                is_default: true,
            },
            ModelOption {
                id: "gemini-4-carbon-medium".into(),
                label: "Gemini 4 Carbon (Medium)".into(),
                description: Some("Balanced speed and reasoning depth".into()),
                is_default: false,
            },
            ModelOption {
                id: "gemini-4-argon-high".into(),
                label: "Gemini 4 Argon (High)".into(),
                description: Some("High-intensity code architecture reasoning".into()),
                is_default: false,
            },
            ModelOption {
                id: "claude-opus-5-5-high".into(),
                label: "Claude Opus 5.5 (High)".into(),
                description: Some("Antigravity Opus deep reasoning mode".into()),
                is_default: false,
            },
            ModelOption {
                id: "claude-sonnet-5-5-high".into(),
                label: "Claude Sonnet 5.5 (High)".into(),
                description: Some("Responsive daily software engineering".into()),
                is_default: false,
            },
            ModelOption {
                id: "gemini-3.8-flash-high".into(),
                label: "Gemini 3.8 Flash (High)".into(),
                description: Some("Low-latency lightweight execution".into()),
                is_default: false,
            },
        ],
    );
    m.insert(
        ProviderKind::Codex,
        vec![
            ModelOption {
                id: "gpt-6.1-sol".into(),
                label: "GPT-6.1-Sol".into(),
                description: Some("Primary daily coding and refactoring model".into()),
                is_default: true,
            },
            ModelOption {
                id: "gpt-6-astra".into(),
                label: "GPT-6-Astra".into(),
                description: Some("Complex systems architecture model".into()),
                is_default: false,
            },
            ModelOption {
                id: "gpt-6.1-terra".into(),
                label: "GPT-6.1-Terra".into(),
                description: Some("Balanced coding and computer-use model".into()),
                is_default: false,
            },
            ModelOption {
                id: "gpt-5.4".into(),
                label: "GPT-5.4".into(),
                description: Some("General-purpose compatible Codex model".into()),
                is_default: false,
            },
        ],
    );
    m.insert(
        ProviderKind::ClaudeCode,
        vec![
            ModelOption {
                id: "claude-opus-5-5".into(),
                label: "Opus 5.5".into(),
                description: Some("Flagship architecture and deep reasoning".into()),
                is_default: true,
            },
            ModelOption {
                id: "claude-sonnet-5-5".into(),
                label: "Sonnet 5.5".into(),
                description: Some("Fast, high-precision coding model".into()),
                is_default: false,
            },
            ModelOption {
                id: "claude-opus-4-6".into(),
                label: "Opus 4.6".into(),
                description: Some("Proven complex engineering model".into()),
                is_default: false,
            },
            ModelOption {
                id: "claude-sonnet-4-6".into(),
                label: "Sonnet 4.6".into(),
                description: Some("Fast everyday development".into()),
                is_default: false,
            },
            ModelOption {
                id: "claude-haiku-5-5".into(),
                label: "Haiku 5.5".into(),
                description: Some("Instant Q&A and codebase search".into()),
                is_default: false,
            },
        ],
    );
    for &kind in ProviderKind::all() {
        m.entry(kind).or_insert_with(|| {
            crate::catalog::fallback_provider_catalog(kind)
                .models
                .into_iter()
                .map(|spec| ModelOption {
                    id: spec.id,
                    label: spec.label,
                    description: (!spec.description.is_empty()).then_some(spec.description),
                    is_default: spec.is_default,
                })
                .collect()
        });
    }
    m
}
