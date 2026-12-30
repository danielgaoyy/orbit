//! Core Agent, Workspace/Worktree, Script, and Detached PTY lifecycle manager inside `orbit-daemon`.

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use chrono::Utc;
use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentMessageKind, AgentStatus, AgentSummary,
    AttentionState, ForkTarget, HostProjectEntry, HostSyncState, KeepAwakeStatus,
    OrchestrationConfig, PendingPermissionSummary, PromptBadge, ProviderKind, ProviderModelCatalog,
    ProviderSubagentDescriptor, ProviderSubagentEvent, QuestionItem, ReasoningEffort, ScheduleSpec,
    SessionMode, TerminalSummary, TimelineEvent, TimelinePayload, ToolCallDetail, ToolCallStatus,
    WorkspaceBoardSnapshot, WorkspaceEventKind, WorkspaceEventRecord, WorkspaceIsolation,
    WorkspaceOrganizeEvent, WorkspaceScriptInfo, WorkspaceScriptKind, WorkspaceScriptStatus,
    WorkspaceSetupProgress, WorkspaceSetupStatus, WorkspaceSummary, WorktreeCreateMode,
    WorktreeHandoffDirection, WorktreeHandoffMode, WorktreeHandoffOutcome, WorktreeHandoffPreview,
};
use orbit_providers::{
    DeferredPromptPriority, DriverCommand, DriverEvent, OrbitMcpLaunchSpec,
    PersistedBackgroundTask, PersistedDeferredPrompt, PromptDeliveryReceipt, PromptOrigin,
    SessionLaunchConfig, clamp_provider_model_effort, find_provider_executable,
    provider_model_supports_fast_mode, spawn_provider_session,
};
use orbit_shim::{
    ShimClient, ShimFrame, ShimMode, ShimSpawnSpec, connect_existing_shim, kill_existing_shim,
    probe_existing_shim, spawn_detached_shim,
};
use orbit_store::OrbitStore;
use tokio::sync::{RwLock, broadcast, mpsc};
use tracing::{info, warn};
use uuid::Uuid;

use crate::fast_copy::{DirShareMode, link_or_clone_dir};
use crate::git::{
    capture_git_tree_snapshot, inspect_git_status, preview_file_edit_diffs_restore,
    preview_git_tree_snapshot_restore, resolve_git_scope, restore_git_tree_snapshot_filtered,
    reverse_apply_file_edit_diffs_filtered,
};
use crate::keep_awake::KeepAwakeManager;
use crate::messaging::{
    AgentMessageDelivery, AgentPromptSource, CoalescedDispatchBatch, QueuedAgentMessage,
    sanitize_human_prompt_for_wire,
};
use crate::workspace_board::{
    append_board_history_file, board_file_path, build_workspace_roster_context_incremental,
    default_board_template, upsert_markdown_section, write_board_file,
};
use crate::workspace_cluster::{allocate_unique_handle, evaluate_auto_cluster, sanitize_handle};
use crate::workspace_runtime::{
    WorkspaceScriptRegistry, allocate_ephemeral_port, build_service_proxy_host,
    create_worktree_with_mode_pooled, load_workspace_manifest_with_fallback,
    run_worktree_setup_hooks, teardown_and_remove_worktree, validate_git_base_ref,
    validate_git_branch_name,
};
use crate::worktree_handoff::{
    HandoffExecutePathsSpec, HandoffPreviewPathsSpec, execute_worktree_handoff_paths,
    force_delete_git_branch, preflight_validate_source_safety, preview_worktree_handoff_paths,
    resolve_git_checkout_info, validate_handoff_branch_name,
};
use crate::worktree_pool::WorktreePool;

mod async_work;
mod driver_supervisor;
mod ingest;
mod lifecycle;
mod permissions;
mod prompt_context;
mod prompt_delivery;
mod prompt_recovery;
mod slots;
mod spill_journal;
pub mod subagent_scheduler;
mod telemetry;
mod terminals;
#[cfg(test)]
mod tests;
mod workspaces;

use slots::{AgentSlots, BoundedKeyRing, ControlSettlementFence, WeakLockHandle, WeakLockMap};

use async_work::{AsyncWorkCache, StatusCommitMeta};
#[cfg(test)]
pub(crate) use driver_supervisor::{
    ORBIT_MCP_REACTIVE_WAKEUP_PROMPT, resolve_effective_system_prompt_append,
};
use driver_supervisor::{
    pending_attribution_journal_prefix, validate_shim_control_response_records_against_store,
};
#[cfg(test)]
use ingest::sanitize_timeline_payload;
use ingest::strip_internal_thinking_tags;
use lifecycle::{has_turn_partial_output_or_mutating_tool, resolve_git_main_checkout_root};
use permissions::{DeliveredPermissionRecord, DeliveredPlanApprovalRecord};
#[cfg(test)]
use prompt_context::read_hermes_personal_memories;
use prompt_delivery::{
    PendingGateCleanup, ShimPendingDispatchVerdict, evaluate_pending_dispatch_against_shim,
};
use spill_journal::{
    BufferPushOutcome, ConflictTurnFence, DRIVER_BOOT_READY_TIMEOUT, GapRebuildTurnState,
    PROMPT_DELIVERY_RECEIPT_TIMEOUT, SegmentSuffixFrameAction, SpillReplayCheckpointArg,
    StreamPushOutcome, StreamingEventBuffer, UnfinalizedPromptTracker, UnfinalizedSentPrompt,
    classify_segment_suffix_frame, derive_legacy_confirmed_open_segment_from_frames,
    merge_reattach_open_streaming_segments, parse_turn_segment_step, spill_jsonl_path,
    spill_manifest_path, spill_stem,
};
#[cfg(test)]
use spill_journal::{TurnSpillManifest, UNFINALIZED_EVENT_BUF_MEM_CAP};
use terminals::LiveTerminal;

#[derive(Debug, Clone)]
pub struct RewindAgentOutcome {
    pub agent: AgentSummary,
    pub to_before_seq: u64,
    pub events: Vec<TimelineEvent>,
    pub restored_files: u32,
    pub restored_prompt: Option<String>,
    pub notice: Option<String>,
}

#[derive(Debug, Clone)]
pub struct RewindPreviewOutcome {
    pub agent_id: String,
    pub to_seq: u64,
    pub checkpoint_kind: orbit_protocol::RewindCheckpointKind,
    pub files: Vec<orbit_protocol::RewindPreviewFile>,
    pub external_conflicts: Vec<String>,
    pub safety_warnings: Option<orbit_protocol::RewindSafetyWarnings>,
}

pub struct ForkAgentSpec {
    pub source_agent_id: String,
    pub up_to_seq: Option<u64>,
    pub target: ForkTarget,
    pub title: Option<String>,
    pub initial_prompt: Option<String>,
    /// True only when the fork's `initial_prompt` was submitted directly by a human (never MCP/router).
    pub initial_prompt_from_human: bool,
}

#[derive(Debug, Clone)]
pub struct ForkAgentOutcome {
    pub agent: AgentSummary,
    pub workspace: Option<WorkspaceSummary>,
}

#[derive(Debug, Clone)]
pub struct ExecuteWorktreeHandoffSpec {
    pub workspace_id: String,
    pub source_agent_id: Option<String>,
    pub direction: WorktreeHandoffDirection,
    pub mode: WorktreeHandoffMode,
    pub target_workspace_id: Option<String>,
    pub include_committed: bool,
    pub branch: Option<String>,
    pub allow_three_way_conflicts: bool,
}

/// Reference-counted broadcast payload with lazy, zero-duplicate wire frame memoization.
///
/// Cloning across all `tokio::sync::broadcast` subscribers (`im_channels`, `push`, `workflows`,
/// `finish_subscriptions`, `wait_barrier`, mesh peers, and N UI WebSocket sessions) is an `O(1)`
/// atomic increment instead of deep-cloning 30+ KB timeline payloads, and subscribed WebSocket
/// sessions share a single JSON + Zstd encode via `OnceLock<axum::body::Bytes>`.
pub struct SharedBroadcast<T> {
    inner: Arc<SharedBroadcastInner<T>>,
}

struct SharedBroadcastInner<T> {
    event: T,
    direct_zstd: std::sync::OnceLock<axum::body::Bytes>,
    direct_json: std::sync::OnceLock<axum::extract::ws::Utf8Bytes>,
    e2ee_zstd: std::sync::OnceLock<axum::body::Bytes>,
    e2ee_json: std::sync::OnceLock<axum::body::Bytes>,
}

impl<T> SharedBroadcast<T> {
    pub fn new(event: T) -> Self {
        Self {
            inner: Arc::new(SharedBroadcastInner {
                event,
                direct_zstd: std::sync::OnceLock::new(),
                direct_json: std::sync::OnceLock::new(),
                e2ee_zstd: std::sync::OnceLock::new(),
                e2ee_json: std::sync::OnceLock::new(),
            }),
        }
    }

    pub(crate) async fn encode_direct_with<F>(
        &self,
        zstd: bool,
        est_bytes: usize,
        build_wire: F,
    ) -> Option<axum::extract::ws::Message>
    where
        T: Clone + Send + Sync + 'static,
        F: FnOnce(T) -> orbit_protocol::WireMessage + Send + 'static,
    {
        use axum::extract::ws::Message as AxumWsMsg;
        if zstd {
            if let Some(cached) = self.inner.direct_zstd.get() {
                return Some(AxumWsMsg::Binary(cached.clone()));
            }
            let raw = if est_bytes >= crate::server::session::ZSTD_BLOCKING_THRESHOLD_BYTES {
                let ev = self.inner.event.clone();
                tokio::task::spawn_blocking(move || {
                    build_wire(ev).encode_zstd_prefixed(3, crate::server::DIRECT_BIN_ZSTD_WIRE)
                })
                .await
                .ok()?
                .ok()?
            } else {
                build_wire(self.inner.event.clone())
                    .encode_zstd_prefixed(3, crate::server::DIRECT_BIN_ZSTD_WIRE)
                    .ok()?
            };
            let bytes = axum::body::Bytes::from(raw);
            let _ = self.inner.direct_zstd.set(bytes.clone());
            Some(AxumWsMsg::Binary(bytes))
        } else {
            if let Some(cached) = self.inner.direct_json.get() {
                return Some(AxumWsMsg::Text(cached.clone()));
            }
            let txt = build_wire(self.inner.event.clone()).to_json_string().ok()?;
            let utf8 = axum::extract::ws::Utf8Bytes::from(txt);
            let _ = self.inner.direct_json.set(utf8.clone());
            Some(AxumWsMsg::Text(utf8))
        }
    }

    pub(crate) async fn encode_e2ee_with<F>(
        &self,
        zstd: bool,
        est_bytes: usize,
        build_wire: F,
    ) -> Option<Vec<u8>>
    where
        T: Clone + Send + Sync + 'static,
        F: FnOnce(T) -> orbit_protocol::WireMessage + Send + 'static,
    {
        if zstd {
            if let Some(cached) = self.inner.e2ee_zstd.get() {
                return Some(cached.to_vec());
            }
            let raw = if est_bytes >= crate::server::session::ZSTD_BLOCKING_THRESHOLD_BYTES {
                let ev = self.inner.event.clone();
                tokio::task::spawn_blocking(move || build_wire(ev).encode_e2ee(true))
                    .await
                    .ok()?
                    .ok()?
            } else {
                build_wire(self.inner.event.clone())
                    .encode_e2ee(true)
                    .ok()?
            };
            let bytes = axum::body::Bytes::from(raw);
            let _ = self.inner.e2ee_zstd.set(bytes.clone());
            Some(bytes.to_vec())
        } else {
            if let Some(cached) = self.inner.e2ee_json.get() {
                return Some(cached.to_vec());
            }
            let raw = build_wire(self.inner.event.clone())
                .encode_e2ee(false)
                .ok()?;
            let bytes = axum::body::Bytes::from(raw);
            let _ = self.inner.e2ee_json.set(bytes.clone());
            Some(bytes.to_vec())
        }
    }
}

impl<T> Clone for SharedBroadcast<T> {
    fn clone(&self) -> Self {
        Self {
            inner: Arc::clone(&self.inner),
        }
    }
}

impl<T: std::fmt::Debug> std::fmt::Debug for SharedBroadcast<T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(&self.inner.event, f)
    }
}

impl<T> std::ops::Deref for SharedBroadcast<T> {
    type Target = T;

    fn deref(&self) -> &Self::Target {
        &self.inner.event
    }
}

impl<T> AsRef<T> for SharedBroadcast<T> {
    fn as_ref(&self) -> &T {
        &self.inner.event
    }
}

impl<T> From<T> for SharedBroadcast<T> {
    fn from(event: T) -> Self {
        Self::new(event)
    }
}

#[derive(Debug, Clone)]
#[allow(clippy::large_enum_variant)]
pub enum DaemonBroadcast {
    AgentUpdated(AgentSummary),
    AgentDeleted(String),
    PendingPermissionsChanged(Vec<PendingPermissionSummary>),
    TimelineLive(SharedBroadcast<TimelineEvent>),
    WorkspaceUpdated(WorkspaceSummary),
    WorkspaceFilesChanged {
        workspace_id: String,
        cwd: String,
        changed_paths: Vec<String>,
        git_changed: bool,
        skills_or_rules_changed: bool,
    },
    WorkspaceSetupProgress(WorkspaceSetupProgress),
    WorkspaceScriptUpdated(WorkspaceScriptInfo),
    ScheduleUpdated(ScheduleSpec),
    ScheduleDeleted(String),
    ConnectedHostRemoved {
        mesh_id: String,
        registration_id: String,
    },
    ProviderSubagentUpdated(ProviderSubagentDescriptor),
    ProviderSubagentTimelineLive(SharedBroadcast<ProviderSubagentEvent>),
    AgentRewound {
        origin_session_id: Uuid,
        outcome: RewindAgentOutcome,
    },
    HostSyncStateUpdated(HostSyncState),
    WorkspaceBoardUpdated(WorkspaceBoardSnapshot),
    WorkspaceEventRecorded(WorkspaceEventRecord),
    WorkspaceOrganizeProgress(WorkspaceOrganizeEvent),
    KeepAwakeStatusUpdated(KeepAwakeStatus),
    AcpAgentsUpdated(Vec<orbit_protocol::AcpAgentAvailability>),
    ArtifactUpdated(orbit_protocol::ArtifactSummary),
    ArtifactDeleted(String),
    ConditionalTimerEvent(orbit_protocol::ConditionalTimerRecord),
    GoalRunEvent(orbit_protocol::GoalRunRecord),
    MonitorWatchEvent(orbit_protocol::MonitorWatchRecord),
    WorkflowRunEvent(orbit_protocol::WorkflowRunRecord),
    FleetVaultChanged {
        origin_session_id: Uuid,
        vault_fingerprint: String,
        revision: u64,
    },
    ComposerDraftUpdated {
        origin_session_id: Uuid,
        draft: orbit_protocol::ComposerDraftState,
    },
    OrchestrationConfigUpdated(OrchestrationConfig),
    AccountSlotsUpdated,
    ConversationFailoverUpdated(orbit_protocol::ConversationFailoverState),
    AccountLoginSessionUpdated(orbit_protocol::AccountLoginSession),
    QuotasUpdated {
        origin_session_id: Option<Uuid>,
        snapshots: Vec<orbit_protocol::ProviderQuotaSnapshot>,
    },
    ProviderModelsUpdated(Vec<orbit_protocol::ProviderModelCatalog>),
    HostCapabilitiesUpdated {
        available_providers: Vec<ProviderKind>,
        readiness: Vec<orbit_protocol::ProviderReadinessInfo>,
        acp_installed_count: u32,
    },
    CliHarnessInstallUpdated(orbit_protocol::CliHarnessInstallJob),
    SessionTelemetryUpdated(orbit_protocol::SessionTelemetrySnapshot),
    /// Emitted authoritatively when a top-level foreground session genuinely settles
    /// (turn ended cleanly, not manually interrupted, no queued follow-up, and zero pending
    /// async subagents, finish subscriptions, background waits, timers, or active goals).
    SessionSettled {
        agent_id: String,
        title: String,
        workspace_id: String,
        preview: Option<String>,
    },
}

const MAX_LIVE_COMPOSER_DRAFTS: usize = 512;

#[derive(Debug, Default)]
struct LiveComposerDraftStore {
    next_rev: u64,
    drafts: HashMap<String, orbit_protocol::ComposerDraftState>,
    last_client_seq: HashMap<(String, String), u64>,
}

impl LiveComposerDraftStore {
    fn remove_agent(&mut self, agent_id: &str) {
        let prefixed = format!("agent:{agent_id}");
        self.drafts.remove(agent_id);
        self.drafts.remove(&prefixed);
        self.last_client_seq
            .retain(|(scope, _), _| scope != agent_id && scope != &prefixed);
    }
}

struct LiveAgentEntry {
    generation: u64,
    /// Persistent per-shim generation token stored alongside `agents.shim_cursor_generation` so
    /// late shutdown/flush snapshots from an older shim generation can NEVER overwrite a newer
    /// shim's cursor after sequence numbers reset (R14-03).
    shim_generation_id: String,
    cmd_tx: mpsc::Sender<DriverCommand>,
    evt_tx: Option<mpsc::WeakSender<DriverEvent>>,
    done_notify: Arc<tokio::sync::Notify>,
    ingest_abort: tokio::task::AbortHandle,
    /// Consumer-authoritative shim frame watermark advanced ONLY by `ingest_task` (or C3 deferred
    /// boundary settlement, R14-04) after all events derived from a frame are consumed and durably
    /// persisted (never shared with the provider actor's `SessionLaunchConfig.shim_seq_tracker`,
    /// R13-02). Because `flush_all_shim_cursors` reads this atomic solely under
    /// `live_agents.read()` without acquiring `unfinalized_prompts`, this also eliminates the
    /// dispatch/stop/flush 3-way lock-order inversion (R13-03).
    persisted_shim_seq: Arc<AtomicU64>,
    /// Highest contiguous `ShimFrameBoundary` sequence already consumed and durably buffered into
    /// `unfinalized_prompts` while a turn awaited Phase C1/C2/C3 settlement (R14-04). Settled into
    /// `persisted_shim_seq` + SQLite immediately when C3 clears the last unfinalized turn.
    deferred_shim_seq: Arc<AtomicU64>,
    /// Latched `true` by `ingest_task` if any strict SQLite persistence write fails during this
    /// generation, freezing both live and deferred cursor advancement (R13-02 / R14-04).
    persist_error_latched: Arc<std::sync::atomic::AtomicBool>,
    /// Multi-failure control-operation SQLite settlement fence (`R38-04` / Wave 4B P1 fix).
    /// While non-zero, `confirmed_shim_cursor` MUST stay strictly `< fence.min_seq()` across
    /// normal boundaries, deferred flushes, and Phase C3a commits so cold reattach replays every
    /// unsettled control response frame.
    control_settlement_fence: Arc<ControlSettlementFence>,
    /// Monotonic progress counter bumped by `ingest_task` on every consumed event / persisted
    /// boundary so `get_or_resume_driver` never aborts a naturally exited driver's consumer while
    /// it is still actively draining backlogged events to SQLite (R14-01).
    ingest_progress: Arc<AtomicU64>,
}

#[derive(Debug, Clone)]
pub enum PtyBroadcast {
    Snapshot(Vec<u8>),
    Output(Vec<u8>),
    Closed,
}

pub struct CreateWorkspaceSpec {
    pub source_cwd: String,
    pub title: Option<String>,
    pub worktree_branch: Option<String>,
    pub base_ref: Option<String>,
    pub isolation: WorkspaceIsolation,
    pub worktree_mode: WorktreeCreateMode,
    pub pr_number: Option<u32>,
    pub parent_workspace_id: Option<String>,
    pub background: bool,
    pub project_root: Option<String>,
    pub mission_goal: Option<String>,
    pub allow_reuse_existing: bool,
    pub is_curated: bool,
}

/// Internal label marker set on remote `WireMessage::CreateAgent` payloads when the caller
/// has already resolved `spec.mode` against any selected profile (preventing the destination
/// daemon from overwriting explicit `Ask` / `SessionMode::Default` with `profile.mode`).
pub const LABEL_MODE_EXACT: &str = "orbit.mode_exact";

/// Server-owned agent labels that define security isolation, router identity, ownership/routing
/// lineage, MCP tool pack capabilities, or internal create-time semantics.
/// These labels are strictly immutable via `update_agent` and MCP tool label updates.
pub(crate) const SERVER_OWNED_AGENT_LABELS: &[&str] = &[
    orbit_protocol::LABEL_MESH_ID,
    orbit_protocol::LABEL_MESH_HOSTS,
    orbit_protocol::LABEL_AGENT_ROLE,
    orbit_protocol::LABEL_SESSION_TIER,
    orbit_protocol::LABEL_ROUTED_BY_AGENT,
    orbit_protocol::LABEL_ROUTED_BY_HOST,
    crate::tools::LABEL_MCP_PACKS,
    LABEL_MODE_EXACT,
];

/// Strip all server-owned authorization, routing, mesh, and capability labels from a mutable
/// label patch so neither local nor remote callers can forge or erase server-owned metadata.
pub(crate) fn strip_server_owned_agent_labels(map: &mut HashMap<String, String>) {
    for key in SERVER_OWNED_AGENT_LABELS {
        map.remove(*key);
    }
}

/// Controls whether `create_and_start_agent_with_labels` should treat `SessionMode::Default`
/// as a legacy sentinel that falls back to `profile.mode` when `profile_id` is set.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ProfileModeResolution {
    /// Legacy compatibility mode for external `WireMessage::CreateAgent` callers that send
    /// `SessionMode::Default` when they want the profile's default mode applied.
    #[default]
    FallbackIfDefault,
    /// Caller already resolved `spec.mode` against any selected profile; preserve `spec.mode`
    /// verbatim (including explicit `Ask` / `SessionMode::Default`).
    Exact,
}

pub struct CreateAgentSpec {
    pub cwd: String,
    pub extra_dirs: Vec<String>,
    pub title: Option<String>,
    pub provider: ProviderKind,
    pub model: Option<String>,
    pub effort: Option<ReasoningEffort>,
    pub fast_mode: Option<bool>,
    pub mode: SessionMode,
    pub profile_mode_resolution: ProfileModeResolution,
    pub initial_prompt: String,
    pub initial_display_prompt: Option<String>,
    pub initial_badges: Vec<PromptBadge>,
    pub worktree: bool,
    pub workspace_id: Option<String>,
    pub parent_agent_id: Option<String>,
    pub parent_host_id: Option<String>,
    pub initial_prompt_source: Option<crate::messaging::AgentPromptSource>,
    pub initial_prompt_from_human: bool,
    pub profile_id: Option<String>,
    pub background: bool,
    pub auto_archive: bool,
    pub base_ref: Option<String>,
    pub worktree_mode: WorktreeCreateMode,
    pub branch: Option<String>,
    pub pr_number: Option<u32>,
    pub handle: Option<String>,
    pub auto_cluster: Option<bool>,
    pub acp_agent_id: Option<String>,
    pub mesh_scope: Option<orbit_protocol::MeshScope>,
    pub max_duration_secs: Option<u64>,
}

/// Monotonically combine two optional [`orbit_protocol::MeshScope`]s, rejecting cross-mesh switches
/// or empty host-allowlist intersections.
pub(crate) fn attenuate_mesh_scope(
    base: Option<&orbit_protocol::MeshScope>,
    requested: Option<&orbit_protocol::MeshScope>,
) -> anyhow::Result<Option<orbit_protocol::MeshScope>> {
    match (base, requested) {
        (None, None) => Ok(None),
        (None, Some(req)) => Ok(orbit_protocol::MeshScope::new(
            req.mesh_id.clone(),
            req.allowed_host_ids.clone(),
        )),
        (Some(b), req) => b
            .attenuate(req)
            .map(Some)
            .map_err(|e| anyhow::anyhow!("{e}")),
    }
}

pub struct AgentOrchestrator {
    self_weak: std::sync::Weak<Self>,
    pub(crate) memory: crate::memory::MemoryEngine,
    home_dir: PathBuf,
    orbit_exe: PathBuf,
    #[cfg(test)]
    orbit_exe_override: std::sync::RwLock<Option<PathBuf>>,
    host_id: String,
    mcp_token: String,
    listen_port: Arc<RwLock<u16>>,
    orch_config: Arc<RwLock<OrchestrationConfig>>,
    store: Arc<OrbitStore>,
    pub scripts: Arc<WorkspaceScriptRegistry>,
    pub guardian: Arc<crate::guardian::GuardianManager>,
    keep_awake: Arc<KeepAwakeManager>,
    provider_catalogs: Arc<RwLock<Option<Vec<ProviderModelCatalog>>>>,
    hooks: Arc<crate::hooks::HooksEngine>,
    pub worktree_pool: Arc<WorktreePool>,
    live_agents: Arc<RwLock<HashMap<String, LiveAgentEntry>>>,
    /// Cohesive per-agent runtime slot registry consolidating 19 per-agent locks & runtime
    /// states (`start_lock`, `gate_lock`, `queue_lock`, `generation`, `live_shim_instance`,
    /// `driver_readiness`, `failed_persist_turns`, `gap_incomplete_turns`, `gap_rebuild_staging`,
    /// `conflict_blocked_turns`, `pre_plan_mode`, `roster_state`, `injected_rule_hashes`,
    /// `suppress_auto_drain`, `pending_initial_prompt`, `turn_usage_recorded`, `last_compaction`,
    /// `last_call_prompt_occupancy`, `deferred_finish`). Dropping a slot in `delete_agent`
    /// atomically reclaims all per-agent state with zero leaks by construction.
    slots: Arc<AgentSlots>,
    /// Weak-keyed per-`(agent_id, message_id)` mutex serializing Phase C2/C3 replay & cleanup.
    /// Automatically removes map entries when the last holder drops.
    /// Strict lock order: `gate_lock` -> `queue_lock` -> `prompt_finalize_locks`.
    prompt_finalize_locks: WeakLockMap<(String, String)>,
    #[cfg(test)]
    protective_flush_pre_commit_barrier: RwLock<Option<Arc<tokio::sync::Barrier>>>,
    #[cfg(test)]
    protective_flush_post_persist_barrier: RwLock<Option<Arc<tokio::sync::Barrier>>>,
    #[cfg(test)]
    protective_flush_pre_c1_barrier: RwLock<Option<Arc<tokio::sync::Barrier>>>,
    #[cfg(test)]
    protective_flush_post_c3a_barrier: RwLock<Option<Arc<tokio::sync::Barrier>>>,
    #[cfg(test)]
    fallback_tail_write_barrier: RwLock<Option<Arc<tokio::sync::Barrier>>>,
    #[cfg(test)]
    protective_flush_phase_b_live_read_barrier: RwLock<Option<Arc<tokio::sync::Barrier>>>,
    #[cfg(test)]
    flush_shim_cursors_pre_store_barrier: RwLock<Option<Arc<tokio::sync::Barrier>>>,
    #[cfg(test)]
    pub(super) archive_post_db_barrier: RwLock<Option<Arc<tokio::sync::Barrier>>>,
    #[cfg(test)]
    ingest_boundary_delay: RwLock<Option<std::time::Duration>>,
    #[cfg(test)]
    control_ack_timeout: RwLock<Option<std::time::Duration>>,
    #[cfg(test)]
    prompt_delivery_receipt_timeout: RwLock<Option<std::time::Duration>>,
    #[cfg(test)]
    fail_pre_sweep_plan_flush_once: std::sync::atomic::AtomicBool,
    #[cfg(test)]
    pub(super) test_generation_pause_lock: RwLock<()>,
    /// Cross-driver-generation tracker of unfinalized Phase B `'sent'` prompts and buffered
    /// turn events awaiting Phase C SQLite `COMMIT` (R6-01 / R6-02 / Nit).
    unfinalized_prompts: Arc<RwLock<UnfinalizedPromptTracker>>,
    pending_questions: RwLock<HashMap<String, Vec<String>>>,
    live_terminals: RwLock<HashMap<String, Arc<LiveTerminal>>>,
    /// Pending permissions keyed by `(agent_id, request_id)`
    pending_permissions: RwLock<HashMap<(String, String), PendingPermissionSummary>>,
    /// Plan approvals currently awaiting an in-flight provider acknowledgement (never reopened
    /// as retryable while delivery outcome is indeterminate).
    in_flight_plan_approvals: RwLock<HashMap<(String, String), ()>>,
    /// Plan approvals whose provider delivery succeeded but whose local SQLite commit has not
    /// yet completed (replayed locally on retry without ever re-dispatching to the provider).
    delivered_plan_approvals: RwLock<HashMap<(String, String), DeliveredPlanApprovalRecord>>,
    /// Provider wire RPC routing `(provider_rpc_id_json, provider_routing_json)` keyed by
    /// `(agent_id, request_id)` captured from `DriverEvent::PermissionRouteRegistered` for SQLite
    /// persistence and deterministic cold-reattach delivery (R20-03).
    pending_permission_routes: RwLock<HashMap<(String, String), (String, String)>>,
    /// Peer-delivered permission decisions whose local atomic SQLite commit has not yet succeeded
    /// (R21-04). Backed by atomic JSON files under `$ORBIT_HOME/permission-delivery-journal/` so
    /// retries and cold restarts finish ONLY the local SQLite commit without re-sending to the peer.
    delivered_permission_decisions: RwLock<HashMap<(String, String), DeliveredPermissionRecord>>,
    /// In-flight `(agent_id, request_id)` permissions currently evaluating `PreToolUse` hooks or
    /// Guardian classification. Any external `resolve_permission` call is rejected until settled.
    evaluating_permissions: Arc<std::sync::Mutex<std::collections::HashSet<(String, String)>>>,
    /// Recently auto-resolved `(agent_id, request_id)` pairs (FIFO ring, cap 512) so trailing
    /// `StatusChanged::AwaitingPermission` events do not flash stale `AttentionState::Permission`
    /// without cache-cliff wipes affecting concurrent agents.
    guardian_auto_resolved_requests: RwLock<BoundedKeyRing<(String, String)>>,
    /// Recently dispatched `PostToolUse` `(agent_id, call_id)` pairs (FIFO ring, cap 2048) so
    /// repeated terminal tool-call snapshots do not double-fire hooks.
    post_tool_hook_dispatched: RwLock<BoundedKeyRing<(String, String)>>,
    /// Recently evaluated `(agent_id, primary_tool, target_summary)` from Claude internal `PreToolUse`
    /// hook so an immediate follow-up `can_use_tool` does not double-fire `PreToolUse` hooks.
    pre_tool_hook_evaluated: RwLock<HashMap<(String, String, String), std::time::Instant>>,
    /// Weak-keyed per-repository mutex serializing concurrent `handoff_worktree` mutations into
    /// shared checkouts; auto-evicts temporary worktree paths when handles drop.
    repo_handoff_locks: WeakLockMap<PathBuf>,
    /// Conflict radar cooldown keyed by `(workspace_id, canonical_file_path)`.
    conflict_cooldowns: RwLock<HashMap<(String, String), std::time::Instant>>,
    /// Monotonic generation counter for deferred-finish grace timers.
    deferred_finish_gen_counter: AtomicU64,
    /// Atomic in-memory mirror of `(has_pending_async_work, waiting_on)` per agent.
    /// Published and read under ONE mutex so concurrent status transitions and WebSocket
    /// broadcasts never observe a torn `(false, Some(...))` pair, while preserving valid
    /// notification-grace-window `(true, None)` snapshots.
    async_work_cache: Arc<std::sync::Mutex<AsyncWorkCache>>,
    #[cfg(test)]
    deferred_settlement_grace_override: std::sync::Mutex<Option<Duration>>,
    /// Enqueue timestamps (`message_id -> queued_at_ms`) for wait/settlement telemetry (capped at 4096 entries).
    notification_queued_at: RwLock<HashMap<String, i64>>,
    /// In-flight AI organizer / summarizer locks keyed by `sum:<agent_id>` or `org:<project_root>`.
    /// Uses a synchronous `std::sync::Mutex` (never held across `.await`) so RAII `OrganizerLockGuard`
    /// always releases the lock and marks `keep_awake` idle on cancellation or panic.
    organizing_locks: Arc<std::sync::Mutex<std::collections::HashSet<String>>>,
    /// Bounded concurrency limiter for background Turn-1 AI auto-naming & summary tasks
    /// so bursts of completing sessions never saturate local CPU or provider API rate limits.
    auto_name_semaphore: Arc<tokio::sync::Semaphore>,
    /// Deadlock-free bounded concurrency admission controller and launch-burst smoother for
    /// managed subagents.
    pub subagent_scheduler: Arc<subagent_scheduler::SubagentScheduler>,
    conditional_timers: RwLock<Option<Arc<crate::timers::ConditionalTimerEngine>>>,
    message_delivery: RwLock<Option<Arc<AgentMessageDelivery>>>,
    personal_router: RwLock<Option<Arc<crate::personal_router::PersonalRouterManager>>>,
    account_slots: RwLock<Option<Arc<crate::account_slots::AccountSlotsManager>>>,
    goals: RwLock<Option<std::sync::Weak<crate::goals::GoalMonitorEngine>>>,
    workspace_watcher: RwLock<Option<Arc<crate::workspace_watcher::WorkspaceWatcherManager>>>,
    live_composer_drafts: std::sync::Mutex<LiveComposerDraftStore>,
    pub broadcast_tx: broadcast::Sender<DaemonBroadcast>,
}

/// RAII guard for an organizer/summarizer lock key that guarantees lock release and
/// `keep_awake.mark_idle` even if the owning async task is cancelled or panics.
pub(crate) struct OrganizerLockGuard {
    locks: Arc<std::sync::Mutex<std::collections::HashSet<String>>>,
    keep_awake: Arc<KeepAwakeManager>,
    key: String,
}

impl Drop for OrganizerLockGuard {
    fn drop(&mut self) {
        let removed = self
            .locks
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .remove(&self.key);
        if removed {
            self.keep_awake.mark_idle(&format!("workflow:{}", self.key));
        }
    }
}

type StoreTask<T> = Box<dyn FnOnce(&OrbitStore) -> T + Send + 'static>;

/// Offload a synchronous `OrbitStore` operation onto Tokio's blocking pool so SQLite WAL
/// locking and fsync never starve async WebSocket, PTY, or streaming provider tasks.
pub(crate) async fn with_store<T, F>(store: &Arc<OrbitStore>, f: F) -> anyhow::Result<T>
where
    T: Send + 'static,
    F: FnOnce(&OrbitStore) -> T + Send + 'static,
{
    let store = Arc::clone(store);
    // Heap-box the closure so debug builds do not copy large captures across
    // nested `tokio::task::spawn_blocking` raw-task construction frames.
    let f: StoreTask<T> = Box::new(f);
    tokio::task::spawn_blocking(move || f(&store))
        .await
        .map_err(|e| anyhow::anyhow!("OrbitStore blocking task failed: {e}"))
}

/// Offload a fallible synchronous `OrbitStore` operation onto Tokio's blocking pool,
/// flattening both `JoinError` and inner error types into `anyhow::Result<T>`.
pub(crate) async fn try_store<T, E, F>(store: &Arc<OrbitStore>, f: F) -> anyhow::Result<T>
where
    T: Send + 'static,
    E: Into<anyhow::Error> + Send + 'static,
    F: FnOnce(&OrbitStore) -> Result<T, E> + Send + 'static,
{
    let store = Arc::clone(store);
    let f: StoreTask<anyhow::Result<T>> = Box::new(move |s| f(s).map_err(Into::into));
    tokio::task::spawn_blocking(move || f(&store))
        .await
        .map_err(|e| anyhow::anyhow!("OrbitStore blocking task failed: {e}"))?
}

static ORBIT_EXE_OVERRIDE: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();

/// Override the resolved `orbit` executable path used when spawning detached `orbit shim`
/// supervisors (primarily for integration tests via `env!("CARGO_BIN_EXE_orbit")`).
pub fn set_orbit_exe_override(path: PathBuf) {
    let _ = ORBIT_EXE_OVERRIDE.set(path);
}

pub(crate) fn resolve_orbit_exe() -> PathBuf {
    if let Some(overridden) = ORBIT_EXE_OVERRIDE.get()
        && overridden.is_file()
    {
        return overridden.clone();
    }
    if let Ok(explicit) = std::env::var("ORBIT_BIN")
        && !explicit.trim().is_empty()
    {
        return PathBuf::from(explicit);
    }
    if let Ok(cargo_bin) = std::env::var("CARGO_BIN_EXE_orbit")
        && !cargo_bin.trim().is_empty()
    {
        let p = PathBuf::from(cargo_bin);
        if p.is_file() {
            return p;
        }
    }
    if let Ok(cur) = std::env::current_exe() {
        let is_orbit_bin = cur
            .file_stem()
            .and_then(|s| s.to_str())
            .is_some_and(|s| s == "orbit");
        if is_orbit_bin {
            return cur;
        }
        let orbit_bin_name = format!("orbit{}", std::env::consts::EXE_SUFFIX);
        let mut anc = cur.parent();
        while let Some(dir) = anc {
            let candidate = dir.join(&orbit_bin_name);
            if candidate.is_file() {
                return candidate;
            }
            anc = dir.parent();
        }
        return cur;
    }
    PathBuf::from(format!("orbit{}", std::env::consts::EXE_SUFFIX))
}

struct OrbitStoreRpcBindingAdapter {
    store: Arc<OrbitStore>,
    agent_id: String,
}

impl orbit_providers::driver::RpcBindingStore for OrbitStoreRpcBindingAdapter {
    fn reserve_rpc_id(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
    ) -> Result<i64, String> {
        self.store
            .reserve_shim_rpc_id(&self.agent_id, shim_generation_id, shim_instance_id, min_id)
            .map_err(|e| e.to_string())
    }

    fn reserve_and_persist_rpc_binding(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        kind: orbit_providers::driver::RpcBindingKind,
        turn_id: &str,
        method: &str,
    ) -> Result<i64, String> {
        let kind_str = match kind {
            orbit_providers::driver::RpcBindingKind::Prompt => "prompt",
            orbit_providers::driver::RpcBindingKind::Control => "control",
        };
        self.store
            .reserve_and_persist_shim_rpc_binding(
                &self.agent_id,
                shim_generation_id,
                shim_instance_id,
                min_id,
                kind_str,
                turn_id,
                method,
            )
            .map_err(|e| e.to_string())
    }

    fn reserve_and_persist_rpc_bindings_batch(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        items: &[(orbit_providers::driver::RpcBindingKind, &str, &str)],
    ) -> Result<Vec<i64>, String> {
        let store_items: Vec<(&str, &str, &str)> = items
            .iter()
            .map(|(kind, turn_id, method)| {
                let kind_str = match kind {
                    orbit_providers::driver::RpcBindingKind::Prompt => "prompt",
                    orbit_providers::driver::RpcBindingKind::Control => "control",
                };
                (kind_str, *turn_id, *method)
            })
            .collect();
        self.store
            .reserve_and_persist_shim_rpc_bindings_batch(
                &self.agent_id,
                shim_generation_id,
                shim_instance_id,
                min_id,
                &store_items,
            )
            .map_err(|e| e.to_string())
    }

    fn reserve_and_persist_control_op_batch(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        op_id: Option<&str>,
        items: &[(
            orbit_providers::driver::RpcBindingKind,
            &str,
            &str,
            &str,
            &str,
        )],
    ) -> Result<Vec<i64>, String> {
        let store_items: Vec<(&str, &str, &str, &str, &str)> = items
            .iter()
            .map(|(kind, turn_id, method, target_field, target_value)| {
                let kind_str = match kind {
                    orbit_providers::driver::RpcBindingKind::Prompt => "prompt",
                    orbit_providers::driver::RpcBindingKind::Control => "control",
                };
                (kind_str, *turn_id, *method, *target_field, *target_value)
            })
            .collect();
        self.store
            .reserve_and_persist_control_op_batch(
                &self.agent_id,
                shim_generation_id,
                shim_instance_id,
                min_id,
                op_id,
                &store_items,
            )
            .map_err(|e| e.to_string())
    }

    fn reserve_and_persist_control_op_batch_with_payloads(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        op_id: Option<&str>,
        items: &[(&str, &str, &str, &str, &str, &str)],
    ) -> Result<Vec<(i64, String, String)>, String> {
        let store_items: Vec<orbit_store::ControlOpBatchItem<'_>> = items
            .iter()
            .map(
                |(kind, turn_id, method, target_field, target_value, wire_template_json)| {
                    orbit_store::ControlOpBatchItem {
                        kind,
                        turn_id,
                        method,
                        target_field,
                        target_value,
                        wire_template_json,
                    }
                },
            )
            .collect();
        self.store
            .reserve_and_persist_control_op_batch_with_payloads(
                &self.agent_id,
                shim_generation_id,
                shim_instance_id,
                min_id,
                op_id,
                &store_items,
            )
            .map_err(|e| e.to_string())
    }

    fn mark_control_op_item_dispatched(&self, op_id: &str, sub_index: i64) -> Result<bool, String> {
        self.store
            .mark_shim_control_op_item_dispatched(op_id, sub_index)
            .map_err(|e| e.to_string())
    }

    fn claim_control_op_item_for_dispatch(
        &self,
        op_id: &str,
        sub_index: i64,
        allow_dispatched_resend: bool,
    ) -> Result<orbit_providers::driver::ControlOpDispatchClaim, String> {
        self.store
            .claim_shim_control_op_item_for_dispatch(op_id, sub_index, allow_dispatched_resend)
            .map(|claim| match claim {
                orbit_store::ControlOpDispatchClaim::Claimed => {
                    orbit_providers::driver::ControlOpDispatchClaim::Claimed
                }
                orbit_store::ControlOpDispatchClaim::NotClaimable => {
                    orbit_providers::driver::ControlOpDispatchClaim::NotClaimable
                }
                orbit_store::ControlOpDispatchClaim::Superseded {
                    newer_op_id,
                    reason,
                    next_reserved_item,
                } => orbit_providers::driver::ControlOpDispatchClaim::Superseded {
                    newer_op_id,
                    reason,
                    next_reserved_item: next_reserved_item
                        .map(|item| Box::new(stored_control_op_to_driver(*item))),
                },
            })
            .map_err(|e| e.to_string())
    }

    fn settle_control_op_item(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        status: &str,
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<Option<orbit_providers::driver::ControlOpSettleOutcome>, String> {
        self.store
            .settle_shim_control_op_item(
                &self.agent_id,
                shim_generation_id,
                shim_instance_id,
                rpc_key,
                status,
                error_message,
                resolved_at_shim_seq,
            )
            .map(|opt| {
                opt.map(|out| orbit_providers::driver::ControlOpSettleOutcome {
                    item: stored_control_op_to_driver(out.item),
                    applied_to_agent: out.applied_to_agent,
                    next_reserved_item: out.next_reserved_item.map(stored_control_op_to_driver),
                })
            })
            .map_err(|e| e.to_string())
    }

    fn reconcile_and_list_resumable_control_ops(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Result<Vec<orbit_providers::driver::PersistedControlOpItem>, String> {
        self.store
            .reconcile_and_list_resumable_shim_control_ops(
                &self.agent_id,
                shim_generation_id,
                shim_instance_id,
            )
            .map(|rows| rows.into_iter().map(stored_control_op_to_driver).collect())
            .map_err(|e| e.to_string())
    }

    fn reconcile_and_list_pending_control_ops(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Result<
        (
            Vec<orbit_providers::driver::PersistedControlOpItem>,
            Vec<orbit_providers::driver::PersistedControlOpItem>,
        ),
        String,
    > {
        self.store
            .reconcile_and_list_pending_shim_control_ops(
                &self.agent_id,
                shim_generation_id,
                shim_instance_id,
            )
            .map(|(dispatched, resumable)| {
                (
                    dispatched
                        .into_iter()
                        .map(stored_control_op_to_driver)
                        .collect(),
                    resumable
                        .into_iter()
                        .map(stored_control_op_to_driver)
                        .collect(),
                )
            })
            .map_err(|e| e.to_string())
    }

    fn fail_pending_control_ops_on_exit(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<usize, String> {
        self.store
            .fail_pending_shim_control_ops_on_exit(
                &self.agent_id,
                shim_generation_id,
                shim_instance_id,
                error_message,
                resolved_at_shim_seq,
            )
            .map_err(|e| e.to_string())
    }

    fn fail_pending_control_ops_on_exit_excluding(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        excluded_rpc_keys: &[String],
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<usize, String> {
        self.store
            .fail_pending_shim_control_ops_on_exit_excluding(
                &self.agent_id,
                shim_generation_id,
                shim_instance_id,
                excluded_rpc_keys,
                error_message,
                resolved_at_shim_seq,
            )
            .map_err(|e| e.to_string())
    }

    fn persist_control_settlement_handoff(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rec: &orbit_providers::driver::ControlSettlementHandoff,
    ) -> Result<(), String> {
        self.store
            .persist_control_settlement_handoff(&orbit_store::DurableControlSettlementRecord {
                version: 1,
                agent_id: self.agent_id.clone(),
                shim_generation_id: shim_generation_id.to_string(),
                shim_instance_id: shim_instance_id.to_string(),
                op_id: rec.op_id.clone(),
                sub_index: rec.sub_index,
                rpc_key: rec.rpc_key.clone(),
                frame_seq: rec.frame_seq,
                target_field: rec.target_field.clone(),
                target_value: rec.target_value.clone(),
                status: rec.status.clone(),
                error_message: rec.error_message.clone(),
            })
            .map_err(|e| e.to_string())
    }

    fn replay_control_settlement_handoff(&self) -> Result<usize, String> {
        self.store
            .replay_control_settlement_handoff(Some(&self.agent_id))
            .map(|(n, _)| n)
            .map_err(|e| e.to_string())
    }

    fn list_unreclaimed_settled_control_rpc_keys(
        &self,
        shim_instance_id: &str,
    ) -> Result<Vec<String>, String> {
        self.store
            .list_unreclaimed_settled_control_ops(Some(&self.agent_id), Some(shim_instance_id))
            .map(|rows| {
                rows.into_iter()
                    .map(|r| r.rpc_key)
                    .filter(|k| !k.trim().is_empty())
                    .collect()
            })
            .map_err(|e| e.to_string())
    }

    fn list_settled_control_rpc_keys(&self, shim_instance_id: &str) -> Result<Vec<String>, String> {
        self.store
            .list_settled_control_rpc_keys_for_instance(Some(&self.agent_id), shim_instance_id)
            .map(|set| set.into_iter().collect())
            .map_err(|e| e.to_string())
    }

    fn mark_control_responses_reclaimed(
        &self,
        shim_instance_id: &str,
        rpc_keys: &[String],
    ) -> Result<(), String> {
        self.store
            .mark_shim_control_responses_reclaimed(&self.agent_id, shim_instance_id, rpc_keys)
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    fn persist_exact_rpc_binding(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        binding: &orbit_providers::driver::PersistedRpcBinding,
    ) -> Result<(), String> {
        let rec = orbit_store::StoredShimRpcBinding {
            agent_id: self.agent_id.clone(),
            shim_generation_id: shim_generation_id.to_string(),
            shim_instance_id: shim_instance_id.to_string(),
            rpc_key: binding.rpc_key.clone(),
            rpc_id_num: binding.rpc_id_num,
            kind: match binding.kind {
                orbit_providers::driver::RpcBindingKind::Prompt => "prompt".into(),
                orbit_providers::driver::RpcBindingKind::Control => "control".into(),
            },
            turn_id: binding.turn_id.clone(),
            method: binding.method.clone(),
            resolved_at_shim_seq: binding.resolved_at_shim_seq,
        };
        self.store
            .upsert_shim_rpc_binding(&rec)
            .map_err(|e| e.to_string())
    }

    fn delete_rpc_binding(&self, shim_generation_id: &str, shim_instance_id: &str, rpc_key: &str) {
        let _ = self.store.delete_shim_rpc_binding(
            &self.agent_id,
            shim_generation_id,
            shim_instance_id,
            rpc_key,
        );
    }

    fn mark_rpc_binding_resolved(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        resolved_at_shim_seq: u64,
    ) {
        let _ = self.store.mark_shim_rpc_binding_resolved(
            &self.agent_id,
            shim_generation_id,
            shim_instance_id,
            rpc_key,
            resolved_at_shim_seq,
        );
    }
}

/// Aggregated durable reconciliation status for a runtime control operation (`R37-02` / `R38-03` /
/// `R38-05`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlOperationStatus {
    pub op_id: String,
    pub status: String,
    pub error_message: Option<String>,
    pub items: Vec<orbit_store::StoredShimControlOperationItem>,
}

impl ControlOperationStatus {
    pub fn into_protocol_view(self) -> orbit_protocol::ControlOperationStatusView {
        let agent_id = self.items.first().map(|i| i.agent_id.clone());
        let items = self
            .items
            .into_iter()
            .map(|i| orbit_protocol::ControlOperationItemView {
                item_index: u32::try_from(i.sub_index.max(0)).unwrap_or(u32::MAX),
                method: i.method,
                field: i.target_field,
                target_value: i.target_value,
                rpc_id: i.rpc_key,
                rpc_id_num: i.rpc_id_num,
                status: i.status,
                error: if i.error_message.trim().is_empty() {
                    None
                } else {
                    Some(i.error_message)
                },
                resolved_at_shim_seq: i.resolved_at_shim_seq,
            })
            .collect();
        orbit_protocol::ControlOperationStatusView {
            op_id: self.op_id,
            found: true,
            agent_id,
            aggregate_status: self.status,
            error: self.error_message,
            items,
        }
    }
}

fn stored_control_op_to_driver(
    op: orbit_store::StoredShimControlOperationItem,
) -> orbit_providers::driver::PersistedControlOpItem {
    orbit_providers::driver::PersistedControlOpItem {
        op_id: op.op_id,
        sub_index: op.sub_index,
        rpc_key: op.rpc_key,
        rpc_id_num: op.rpc_id_num,
        method: op.method,
        target_field: op.target_field,
        target_value: op.target_value,
        request_payload: op.request_payload,
        status: op.status,
        error_message: op.error_message,
        resolved_at_shim_seq: op.resolved_at_shim_seq,
    }
}

fn stored_rpc_binding_to_driver(
    b: orbit_store::StoredShimRpcBinding,
) -> orbit_providers::driver::PersistedRpcBinding {
    orbit_providers::driver::PersistedRpcBinding {
        rpc_key: b.rpc_key,
        rpc_id_num: b.rpc_id_num,
        kind: if b.kind == "control" {
            orbit_providers::driver::RpcBindingKind::Control
        } else {
            orbit_providers::driver::RpcBindingKind::Prompt
        },
        turn_id: b.turn_id,
        method: b.method,
        resolved_at_shim_seq: b.resolved_at_shim_seq,
    }
}

impl AgentOrchestrator {
    #[allow(clippy::too_many_arguments)]
    pub async fn new(
        home_dir: PathBuf,
        host_id: String,
        mcp_token: String,
        listen_port: Arc<RwLock<u16>>,
        orch_config: Arc<RwLock<OrchestrationConfig>>,
        store: Arc<OrbitStore>,
        scripts: Arc<WorkspaceScriptRegistry>,
        keep_awake: Arc<KeepAwakeManager>,
        provider_catalogs: Arc<RwLock<Option<Vec<ProviderModelCatalog>>>>,
        hooks: Arc<crate::hooks::HooksEngine>,
    ) -> Arc<Self> {
        let orbit_exe = resolve_orbit_exe();
        let (broadcast_tx, _) = broadcast::channel(2048);
        let worktree_pool = WorktreePool::with_default_config(home_dir.clone());
        let guardian = crate::guardian::GuardianManager::with_tier2(
            home_dir.clone(),
            Some(Arc::clone(&store)),
            Arc::new(crate::guardian_llm::LlmGuardianClassifier::new(Some(
                Arc::clone(&provider_catalogs),
            ))),
        );
        let memory = crate::memory::MemoryEngine::new(
            store.clone(),
            crate::DaemonPersistedConfig::load(&home_dir).memory_embedding,
            crate::platform::resolve_user_home_dir().map(|p| p.join(".hermes/memories")),
        );
        let subagent_scheduler =
            subagent_scheduler::SubagentScheduler::new(Arc::clone(&orch_config));
        Arc::new_cyclic(|weak| Self {
            self_weak: weak.clone(),
            memory,
            home_dir,
            orbit_exe,
            #[cfg(test)]
            orbit_exe_override: std::sync::RwLock::new(None),
            host_id,
            mcp_token,
            listen_port,
            orch_config,
            store,
            scripts,
            guardian,
            keep_awake,
            provider_catalogs,
            hooks,
            worktree_pool,
            live_agents: Arc::new(RwLock::new(HashMap::new())),
            slots: Arc::new(AgentSlots::new()),
            prompt_finalize_locks: WeakLockMap::new(),
            #[cfg(test)]
            protective_flush_pre_commit_barrier: RwLock::new(None),
            #[cfg(test)]
            protective_flush_post_persist_barrier: RwLock::new(None),
            #[cfg(test)]
            protective_flush_pre_c1_barrier: RwLock::new(None),
            #[cfg(test)]
            protective_flush_post_c3a_barrier: RwLock::new(None),
            #[cfg(test)]
            fallback_tail_write_barrier: RwLock::new(None),
            #[cfg(test)]
            protective_flush_phase_b_live_read_barrier: RwLock::new(None),
            #[cfg(test)]
            flush_shim_cursors_pre_store_barrier: RwLock::new(None),
            #[cfg(test)]
            archive_post_db_barrier: RwLock::new(None),
            #[cfg(test)]
            ingest_boundary_delay: RwLock::new(None),
            #[cfg(test)]
            control_ack_timeout: RwLock::new(None),
            #[cfg(test)]
            prompt_delivery_receipt_timeout: RwLock::new(None),
            #[cfg(test)]
            fail_pre_sweep_plan_flush_once: std::sync::atomic::AtomicBool::new(false),
            #[cfg(test)]
            test_generation_pause_lock: RwLock::new(()),
            unfinalized_prompts: Arc::new(RwLock::new(UnfinalizedPromptTracker::default())),
            pending_questions: RwLock::new(HashMap::new()),
            live_terminals: RwLock::new(HashMap::new()),
            pending_permissions: RwLock::new(HashMap::new()),
            in_flight_plan_approvals: RwLock::new(HashMap::new()),
            delivered_plan_approvals: RwLock::new(HashMap::new()),
            pending_permission_routes: RwLock::new(HashMap::new()),
            delivered_permission_decisions: RwLock::new(HashMap::new()),
            evaluating_permissions: Arc::new(std::sync::Mutex::new(
                std::collections::HashSet::new(),
            )),
            guardian_auto_resolved_requests: RwLock::new(BoundedKeyRing::new(512)),
            post_tool_hook_dispatched: RwLock::new(BoundedKeyRing::new(2048)),
            pre_tool_hook_evaluated: RwLock::new(HashMap::new()),
            repo_handoff_locks: WeakLockMap::new(),
            conflict_cooldowns: RwLock::new(HashMap::new()),
            deferred_finish_gen_counter: AtomicU64::new(1),
            async_work_cache: Arc::new(std::sync::Mutex::new(AsyncWorkCache::default())),
            #[cfg(test)]
            deferred_settlement_grace_override: std::sync::Mutex::new(None),
            notification_queued_at: RwLock::new(HashMap::new()),
            organizing_locks: Arc::new(std::sync::Mutex::new(std::collections::HashSet::new())),
            auto_name_semaphore: Arc::new(tokio::sync::Semaphore::new(2)),
            subagent_scheduler,
            conditional_timers: RwLock::new(None),
            message_delivery: RwLock::new(None),
            personal_router: RwLock::new(None),
            account_slots: RwLock::new(None),
            goals: RwLock::new(None),
            workspace_watcher: RwLock::new(None),
            live_composer_drafts: std::sync::Mutex::new(LiveComposerDraftStore::default()),
            broadcast_tx,
        })
    }

    /// Ephemeral, lock-minimal live composer draft sync (zero SQLite I/O on keystrokes).
    /// Broadcasts accepted updates to all OTHER connected sessions (`origin_session_id` skipped).
    #[allow(clippy::too_many_arguments)]
    pub fn sync_live_composer_draft(
        &self,
        origin_session_id: Uuid,
        scope_key: &str,
        text: String,
        config: Option<orbit_protocol::ComposerDraftConfig>,
        client_id: String,
        client_seq: u64,
        updated_at_ms: i64,
    ) -> Option<orbit_protocol::ComposerDraftState> {
        let scope = scope_key.trim();
        if scope.is_empty() || scope.len() > 256 {
            return None;
        }
        let bounded_text = orbit_protocol::truncate_utf8_bytes(
            &text,
            orbit_protocol::MAX_SYNCED_COMPOSER_DRAFT_BYTES,
        );
        let clean_client_id = client_id.trim().to_string();
        let draft = {
            let mut guard = self
                .live_composer_drafts
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            if !clean_client_id.is_empty() && client_seq > 0 {
                let seq_key = (scope.to_string(), clean_client_id.clone());
                if let Some(&prev_seq) = guard.last_client_seq.get(&seq_key)
                    && client_seq <= prev_seq
                {
                    return None;
                }
                let store = &mut *guard;
                store.last_client_seq.insert(seq_key, client_seq);
                if store.last_client_seq.len() > MAX_LIVE_COMPOSER_DRAFTS * 4 {
                    let drafts_ref = &store.drafts;
                    store
                        .last_client_seq
                        .retain(|(s, _), _| s == scope || drafts_ref.contains_key(s));
                }
            }
            if let Some(existing) = guard.drafts.get(scope)
                && existing.text == bounded_text
                && existing.config == config
            {
                return None;
            }
            if bounded_text.is_empty() && config.is_none() && !guard.drafts.contains_key(scope) {
                return None;
            }
            guard.next_rev = guard.next_rev.saturating_add(1);
            let rev = guard.next_rev;
            let state = orbit_protocol::ComposerDraftState {
                scope_key: scope.to_string(),
                text: bounded_text,
                config,
                revision: rev,
                updated_at_ms,
                origin_client_id: (!clean_client_id.is_empty()).then_some(clean_client_id),
            };
            if state.text.is_empty() && state.config.is_none() {
                guard.drafts.remove(scope);
            } else {
                guard.drafts.insert(scope.to_string(), state.clone());
                if guard.drafts.len() > MAX_LIVE_COMPOSER_DRAFTS
                    && let Some(oldest_key) = guard
                        .drafts
                        .iter()
                        .filter(|(k, _)| {
                            k.as_str() != orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE
                        })
                        .min_by_key(|(_, v)| v.revision)
                        .map(|(k, _)| k.clone())
                {
                    guard.drafts.remove(&oldest_key);
                }
            }
            state
        };
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::ComposerDraftUpdated {
                origin_session_id,
                draft: draft.clone(),
            });
        Some(draft)
    }

    /// Clear live draft text (and optionally config) for a scope when a prompt is sent or an
    /// agent is archived/deleted, broadcasting the clear to all other connected devices.
    pub fn clear_live_composer_draft(
        &self,
        origin_session_id: Uuid,
        scope_key: &str,
        preserve_config: bool,
    ) {
        self.clear_live_composer_draft_with_options(
            origin_session_id,
            scope_key,
            preserve_config,
            false,
        );
    }

    /// Same as [`Self::clear_live_composer_draft`], optionally emitting a monotonic clear
    /// broadcast even when daemon memory held no entry for `scope_key` (e.g. sender flushed
    /// Send before its 80ms coalesced draft frame arrived, or after a daemon restart while
    /// peer clients still hold a local draft).
    pub fn clear_live_composer_draft_with_options(
        &self,
        origin_session_id: Uuid,
        scope_key: &str,
        preserve_config: bool,
        broadcast_if_missing: bool,
    ) {
        let scope = scope_key.trim();
        if scope.is_empty() {
            return;
        }
        let maybe_cleared = {
            let mut guard = self
                .live_composer_drafts
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            let existing = guard.drafts.get(scope).cloned();
            match existing {
                None => {
                    if !broadcast_if_missing {
                        return;
                    }
                    guard.next_rev = guard.next_rev.saturating_add(1);
                    Some(orbit_protocol::ComposerDraftState {
                        scope_key: scope.to_string(),
                        text: String::new(),
                        config: None,
                        revision: guard.next_rev,
                        updated_at_ms: Utc::now().timestamp_millis(),
                        origin_client_id: None,
                    })
                }
                Some(existing) if preserve_config => {
                    if existing.text.is_empty() && !broadcast_if_missing {
                        return;
                    }
                    guard.next_rev = guard.next_rev.saturating_add(1);
                    let cleared = orbit_protocol::ComposerDraftState {
                        scope_key: scope.to_string(),
                        text: String::new(),
                        config: existing.config,
                        revision: guard.next_rev,
                        updated_at_ms: Utc::now().timestamp_millis(),
                        origin_client_id: None,
                    };
                    if cleared.config.is_none() {
                        guard.drafts.remove(scope);
                    } else {
                        guard.drafts.insert(scope.to_string(), cleared.clone());
                    }
                    Some(cleared)
                }
                Some(_) => {
                    guard.drafts.remove(scope);
                    guard.next_rev = guard.next_rev.saturating_add(1);
                    Some(orbit_protocol::ComposerDraftState {
                        scope_key: scope.to_string(),
                        text: String::new(),
                        config: None,
                        revision: guard.next_rev,
                        updated_at_ms: Utc::now().timestamp_millis(),
                        origin_client_id: None,
                    })
                }
            }
        };
        if let Some(draft) = maybe_cleared {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::ComposerDraftUpdated {
                    origin_session_id,
                    draft,
                });
        }
    }

    /// Return all non-empty live composer drafts currently held in daemon memory.
    pub fn snapshot_live_composer_drafts(&self) -> Vec<orbit_protocol::ComposerDraftState> {
        let guard = self
            .live_composer_drafts
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        let mut out: Vec<orbit_protocol::ComposerDraftState> =
            guard.drafts.values().cloned().collect();
        out.sort_by_key(|d| d.revision);
        out
    }

    pub async fn set_conditional_timers(&self, timers: Arc<crate::timers::ConditionalTimerEngine>) {
        *self.conditional_timers.write().await = Some(timers);
    }

    pub(super) async fn conditional_timers(
        &self,
    ) -> Option<Arc<crate::timers::ConditionalTimerEngine>> {
        self.conditional_timers.read().await.clone()
    }

    pub async fn set_message_delivery(&self, delivery: Arc<AgentMessageDelivery>) {
        *self.message_delivery.write().await = Some(delivery);
    }

    pub(super) async fn message_delivery(&self) -> Option<Arc<AgentMessageDelivery>> {
        self.message_delivery.read().await.clone()
    }

    pub async fn set_personal_router(
        &self,
        router: Arc<crate::personal_router::PersonalRouterManager>,
    ) {
        *self.personal_router.write().await = Some(router);
    }

    pub(crate) async fn personal_router(
        &self,
    ) -> Option<Arc<crate::personal_router::PersonalRouterManager>> {
        self.personal_router.read().await.clone()
    }

    pub async fn set_account_slots(&self, mgr: Arc<crate::account_slots::AccountSlotsManager>) {
        *self.account_slots.write().await = Some(mgr);
    }

    pub(crate) async fn account_slots(
        &self,
    ) -> Option<Arc<crate::account_slots::AccountSlotsManager>> {
        self.account_slots.read().await.clone()
    }

    pub async fn set_goals(&self, goals: &Arc<crate::goals::GoalMonitorEngine>) {
        *self.goals.write().await = Some(Arc::downgrade(goals));
    }

    pub(crate) async fn goals(&self) -> Option<Arc<crate::goals::GoalMonitorEngine>> {
        self.goals
            .read()
            .await
            .as_ref()
            .and_then(std::sync::Weak::upgrade)
    }

    pub async fn set_workspace_watcher(
        &self,
        watcher: Arc<crate::workspace_watcher::WorkspaceWatcherManager>,
    ) {
        *self.workspace_watcher.write().await = Some(watcher);
    }

    /// Invalidate per-agent cached `<WORKSPACE_RULES>` injection hashes for every active agent
    /// inside `workspace_id` so edited `.orbit/rules/*`, `.claude/rules/*`, or `AGENTS.md` files
    /// take effect immediately on the next prompt turn.
    pub async fn invalidate_workspace_rules_cache(&self, workspace_id: &str) {
        let ws_id = workspace_id.to_string();
        let Ok(agents) = self
            .try_store(move |s| s.list_agents_filtered(Some(&ws_id), false, true, None))
            .await
        else {
            return;
        };
        if agents.is_empty() {
            return;
        }
        let agent_ids: std::collections::HashSet<String> =
            agents.into_iter().map(|ag| ag.agent_id).collect();
        self.slots.clear_injected_rule_hashes(Some(&agent_ids));
    }

    pub(super) fn effective_orbit_exe(&self) -> PathBuf {
        #[cfg(test)]
        if let Ok(guard) = self.orbit_exe_override.read()
            && let Some(ref path) = *guard
        {
            return path.clone();
        }
        self.orbit_exe.clone()
    }

    /// Offload a synchronous `OrbitStore` closure onto Tokio's blocking pool so heavy SQLite
    /// WAL reads/writes never stall async WebSocket, PTY, or streaming provider tasks.
    pub(crate) async fn with_store<T, F>(&self, f: F) -> anyhow::Result<T>
    where
        T: Send + 'static,
        F: FnOnce(&OrbitStore) -> T + Send + 'static,
    {
        with_store(&self.store, f).await
    }

    /// Offload a fallible synchronous `OrbitStore` closure onto Tokio's blocking pool,
    /// flattening both `JoinError` and the inner error into `anyhow::Result<T>`.
    pub(crate) async fn try_store<T, E, F>(&self, f: F) -> anyhow::Result<T>
    where
        T: Send + 'static,
        E: Into<anyhow::Error> + Send + 'static,
        F: FnOnce(&OrbitStore) -> Result<T, E> + Send + 'static,
    {
        try_store(&self.store, f).await
    }

    pub fn keep_awake(&self) -> &Arc<KeepAwakeManager> {
        &self.keep_awake
    }

    pub(crate) fn orch_config(&self) -> Arc<RwLock<OrchestrationConfig>> {
        Arc::clone(&self.orch_config)
    }

    /// Return `true` when at least one in-memory live session belongs to `provider`.
    pub async fn has_live_provider_session(&self, provider: ProviderKind) -> bool {
        let live_ids: Vec<String> = self.live_agents.read().await.keys().cloned().collect();
        if live_ids.is_empty() {
            return false;
        }
        self.try_store(move |s| {
            for id in live_ids {
                if let Some(agent) = s.get_agent(&id)?
                    && agent.provider == provider
                {
                    return Ok::<bool, orbit_store::StoreError>(true);
                }
            }
            Ok(false)
        })
        .await
        .unwrap_or(false)
    }

    pub(crate) fn auto_name_semaphore(&self) -> &Arc<tokio::sync::Semaphore> {
        &self.auto_name_semaphore
    }

    pub(crate) fn store(&self) -> &OrbitStore {
        &self.store
    }

    pub(crate) fn home_dir(&self) -> &Path {
        &self.home_dir
    }

    pub(crate) fn try_acquire_organizer_lock(&self, key: &str) -> Option<OrganizerLockGuard> {
        let acquired = self
            .organizing_locks
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .insert(key.to_string());
        if acquired {
            self.keep_awake.mark_busy(format!("workflow:{key}"));
            Some(OrganizerLockGuard {
                locks: Arc::clone(&self.organizing_locks),
                keep_awake: Arc::clone(&self.keep_awake),
                key: key.to_string(),
            })
        } else {
            None
        }
    }

    pub(crate) async fn resolve_launch_executable(
        &self,
        provider: ProviderKind,
        acp_agent_id: Option<&str>,
    ) -> anyhow::Result<(PathBuf, Option<orbit_protocol::AcpAgentSpec>)> {
        let lookup_once = || {
            let home_dir = self.home_dir.clone();
            let acp_id = acp_agent_id.map(ToOwned::to_owned);
            tokio::task::spawn_blocking(move || {
                if provider == ProviderKind::Acp {
                    let id = acp_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .ok_or_else(|| {
                            anyhow::anyhow!("`acp_agent_id` is required when provider is `acp`")
                        })?;
                    let spec =
                        orbit_providers::get_acp_agent_spec(&home_dir, id).ok_or_else(|| {
                            anyhow::anyhow!("ACP agent `{id}` not found in registry on this host")
                        })?;
                    if !spec.enabled {
                        anyhow::bail!("ACP agent `{id}` is disabled on this host");
                    }
                    let exe = orbit_providers::resolve_acp_agent_command(&spec.command)
                        .ok_or_else(|| {
                            let hint = spec
                                .install_hint
                                .as_deref()
                                .map(|h| format!(" (install: `{h}`)"))
                                .unwrap_or_default();
                            anyhow::anyhow!(
                                "ACP agent `{}` executable (`{}`) not found on host PATH{hint}",
                                spec.name,
                                spec.command
                            )
                        })?;
                    return Ok((exe, Some(spec)));
                }

                let exe = find_provider_executable(provider).ok_or_else(|| {
                    anyhow::anyhow!(
                        "{} binary (`{}`) not found on host PATH",
                        provider.display_name(),
                        provider.default_binary()
                    )
                })?;
                Ok((exe, None))
            })
        };

        let first = lookup_once()
            .await
            .map_err(|e| anyhow::anyhow!("executable resolution task failed: {e}"))?;
        match first {
            Ok(found) => Ok(found),
            Err(first_err) => {
                // Retry once after refreshing login-shell PATH & Windows registry PATH so a CLI
                // installed while the daemon is already running launches immediately without restart.
                orbit_providers::invalidate_windows_fresh_path_cache();
                orbit_providers::invalidate_shell_snapshot();
                let _ = orbit_providers::resolve_login_shell_env().await;
                lookup_once()
                    .await
                    .map_err(|e| anyhow::anyhow!("executable resolution task failed: {e}"))?
                    .or(Err(first_err))
            }
        }
    }

    pub(crate) async fn invalidate_roster_fingerprint(&self, agent_id: &str) {
        self.slots.with_existing_state_mut(agent_id, |st| {
            st.roster_state = None;
        });
    }

    pub(super) async fn current_generation(&self, agent_id: &str) -> u64 {
        #[cfg(test)]
        let _pause = self.test_generation_pause_lock.read().await;
        self.slots
            .with_existing_state(agent_id, |st| st.generation)
            .unwrap_or(0)
    }

    pub(super) fn current_generation_sync(&self, agent_id: &str) -> u64 {
        self.slots
            .with_existing_state(agent_id, |st| st.generation)
            .unwrap_or(0)
    }

    pub(super) async fn bump_generation(&self, agent_id: &str) -> u64 {
        self.slots.with_state_mut(agent_id, |st| {
            st.generation = st.generation.saturating_add(1);
            st.generation
        })
    }

    pub(super) async fn live_agent_tx(
        &self,
        agent_id: &str,
    ) -> Option<mpsc::Sender<DriverCommand>> {
        self.live_agents
            .read()
            .await
            .get(agent_id)
            .filter(|e| !e.cmd_tx.is_closed())
            .map(|e| e.cmd_tx.clone())
    }

    pub(super) async fn live_agent_tx_with_real_flag(
        &self,
        agent_id: &str,
    ) -> Option<(mpsc::Sender<DriverCommand>, bool)> {
        self.live_agents
            .read()
            .await
            .get(agent_id)
            .filter(|e| e.evt_tx.is_some() || !e.cmd_tx.is_closed())
            .map(|e| (e.cmd_tx.clone(), e.evt_tx.is_some()))
    }

    /// Activate live shim reattachment and startup agent recovery once the Daemon HTTP/WS listener
    /// is bound (must NOT be called from short-lived CLI read commands like `orbit pair`).
    pub async fn activate_runtime(self: &Arc<Self>) {
        // Snapshot pre-existing Claude & Pi MCP config files BEFORE recovery can spawn new sessions
        // so the startup reaper can never delete fresh files written by newly launching agents.
        let runtime_dir = self.claude_runtime_dir();
        let (claude_mcp_candidates, pi_mcp_candidates) = tokio::task::spawn_blocking(move || {
            (
                orbit_providers::snapshot_claude_mcp_config_files(&runtime_dir),
                orbit_providers::snapshot_pi_mcp_config_files(&runtime_dir),
            )
        })
        .await
        .unwrap_or_default();

        self.reattach_surviving_terminals().await;
        if let Some(protected_agent_ids) = self.reattach_or_recover_agents().await
            && (!claude_mcp_candidates.is_empty() || !pi_mcp_candidates.is_empty())
        {
            tokio::task::spawn_blocking(move || {
                let reaped_claude = orbit_providers::reap_snapshotted_claude_mcp_configs(
                    &claude_mcp_candidates,
                    &protected_agent_ids,
                );
                let reaped_pi = orbit_providers::reap_snapshotted_pi_mcp_configs(
                    &pi_mcp_candidates,
                    &protected_agent_ids,
                );
                let reaped = reaped_claude + reaped_pi;
                if reaped > 0 {
                    info!(
                        reaped,
                        reaped_claude, reaped_pi, "Reaped stale MCP config files on startup"
                    );
                }
            });
        }
        let pool = Arc::clone(&self.worktree_pool);
        tokio::spawn(async move {
            let pruned = pool.prune_stale_standbys().await;
            if pruned > 0 {
                info!(pruned, "Pruned stale worktree pool standbys on startup");
            }
        });
    }

    /// Clean up all warm worktree pool standbys on graceful daemon shutdown.
    pub async fn shutdown_worktree_pool(&self) {
        let removed = self.worktree_pool.shutdown_cleanup().await;
        if removed > 0 {
            info!(
                removed,
                "Cleaned up warm worktree pool standbys on shutdown"
            );
        }
    }

    /// Persist the exact last durably persisted `orbit-shim` frame sequence for every live agent
    /// right before a daemon shutdown or self-upgrade hot-restart so reattached shims resume
    /// strictly from the gap without replaying already-ingested history or skipping unconsumed
    /// / unflushed frames (R13-02).
    ///
    /// Lock-order & cross-generation invariants (R13-03 / R14-03): acquires ONLY
    /// `live_agents.read()`, snapshots `(agent_id, shim_generation_id, persisted_shim_seq)` and
    /// immediately drops the lock without touching `unfinalized_prompts`; SQLite then applies a
    /// generation-conditional forward-only update so a late snapshot from an older shim generation
    /// can NEVER overwrite a newer shim's reset cursor.
    pub async fn flush_all_shim_cursors(&self) {
        let entries: Vec<(String, String, u64)> = self
            .live_agents
            .read()
            .await
            .iter()
            .map(|(aid, entry)| {
                (
                    aid.clone(),
                    entry.shim_generation_id.clone(),
                    entry.persisted_shim_seq.load(Ordering::Acquire),
                )
            })
            .filter(|(_, _, seq)| *seq > 0)
            .collect();
        if entries.is_empty() {
            return;
        }
        #[cfg(test)]
        {
            let barrier = self
                .flush_shim_cursors_pre_store_barrier
                .read()
                .await
                .clone();
            if let Some(b) = barrier {
                b.wait().await;
                b.wait().await;
            }
        }
        let _ = self
            .with_store(move |s| {
                for (aid, gen_id, seq) in entries {
                    let _ = s.set_agent_shim_cursor_for_generation(&aid, &gen_id, seq);
                }
            })
            .await;
    }

    /// Immediately settles any `ShimFrameBoundary` sequence that was deferred while an unfinalized
    /// turn awaited Phase C1/C2/C3 completion (R14-04), so even if ZERO further upstream frames
    /// arrive after C3, shutdown and cold reattach see the advanced cursor and never replay the
    /// already-committed turn.
    ///
    /// Lock-order invariant (R13-03): acquires `live_agents.read()` ONLY to snapshot handles and
    /// drops it BEFORE acquiring `unfinalized_prompts.read()`.
    pub(super) async fn settle_deferred_shim_cursor_if_clear(&self, agent_id: &str) {
        let snap = {
            let live_guard = self.live_agents.read().await;
            live_guard.get(agent_id).map(|e| {
                (
                    e.generation,
                    e.shim_generation_id.clone(),
                    Arc::clone(&e.persisted_shim_seq),
                    Arc::clone(&e.deferred_shim_seq),
                    Arc::clone(&e.persist_error_latched),
                    Arc::clone(&e.control_settlement_fence),
                )
            })
        };
        let Some((live_gen, shim_gen_id, persisted_seq, deferred_seq, persist_err, control_fence)) =
            snap
        else {
            return;
        };
        let candidate_seq = {
            let tracker = self.unfinalized_prompts.read().await;
            if tracker.has_unflushed_in_memory_events(agent_id)
                || tracker.has_unfinalized_for_agent(agent_id)
            {
                return;
            }
            if persist_err.load(Ordering::Acquire) || self.has_active_gap_rebuild(agent_id) {
                return;
            }
            let raw = deferred_seq.load(Ordering::Acquire);
            control_fence.clamp_cursor(raw)
        };
        if candidate_seq <= persisted_seq.load(Ordering::Acquire) {
            return;
        }
        if self.current_generation(agent_id).await != live_gen {
            return;
        }
        let aid = agent_id.to_string();
        let sgen = shim_gen_id.clone();
        if let Ok(true) = self
            .try_store(move |s| s.set_agent_shim_cursor_for_generation(&aid, &sgen, candidate_seq))
            .await
            && self.current_generation(agent_id).await == live_gen
        {
            persisted_seq.fetch_max(candidate_seq, Ordering::Release);
            let spill_dir = self.spill_dir();
            let prefix = pending_attribution_journal_prefix(agent_id, &shim_gen_id);
            let _ = orbit_providers::driver::cleanup_confirmed_attribution_journals(
                &spill_dir,
                &prefix,
                candidate_seq,
            );
        }
    }

    pub async fn list_live_agent_ids(&self) -> Vec<String> {
        self.live_agents.read().await.keys().cloned().collect()
    }

    /// Snapshot `(agent_id, generation)` pairs across all currently live runtimes so idle
    /// cleanup can pass exact generation fences into [`Self::close_idle_runtime_for_cleanup`].
    pub(crate) async fn list_live_agent_generations(&self) -> Vec<(String, u64)> {
        self.live_agents
            .read()
            .await
            .iter()
            .map(|(id, entry)| (id.clone(), entry.generation))
            .collect()
    }

    /// Returns `true` when any live agent runtime is actively busy in the foreground
    /// (`Initializing`, `Running`, `AutonomousWakeup`, `AwaitingPermission`), has an unfinalized
    /// or pending initial prompt, or is undergoing an in-flight account slot switch.
    ///
    /// Used by periodic idle maintenance so a warm idle Personal Router or dormant resumed agent
    /// does not permanently starve SQLite WAL checkpoints and incremental vacuum.
    pub async fn has_foreground_busy_agents(&self) -> bool {
        let live_ids = self.list_live_agent_ids().await;
        if live_ids.is_empty() {
            return false;
        }
        {
            let tracker = self.unfinalized_prompts.read().await;
            if live_ids
                .iter()
                .any(|aid| tracker.has_in_flight_prompt_for_agent(aid))
            {
                return true;
            }
        }
        for aid in &live_ids {
            if self
                .slots
                .with_existing_state(aid, |st| {
                    st.pending_initial_prompt
                        || st.awaiting_initial_turn_start
                        || st.account_switch_in_flight
                })
                .unwrap_or(false)
            {
                return true;
            }
        }
        let ids_for_store = live_ids;
        // Single batch query failing CLOSED (`true` = assume busy) on any SQLite/parse error.
        self.with_store(move |s| s.any_agent_foreground_busy(&ids_for_store))
            .await
            .map(|res| res.unwrap_or(true))
            .unwrap_or(true)
    }

    /// Return the account slot ID (`"default"`, `"slot_1"`, ...) that a currently live agent's
    /// shim actually booted with, if any.
    pub async fn live_account_slot_id(&self, agent_id: &str) -> Option<String> {
        let is_live = self.live_agents.read().await.contains_key(agent_id);
        if !is_live {
            return None;
        }
        self.slots
            .with_existing_state(agent_id, |st| st.started_account_slot_id.clone())
            .flatten()
    }

    /// Snapshot `(agent_id -> started_account_slot_id)` across all currently live shims so
    /// batch `ListAgents` snapshots project each live conversation's exact running account slot.
    pub async fn live_account_slot_map(&self) -> HashMap<String, String> {
        let live_ids: Vec<String> = self.live_agents.read().await.keys().cloned().collect();
        let mut out = HashMap::new();
        for aid in live_ids {
            if let Some(slot_id) = self
                .slots
                .with_existing_state(&aid, |st| st.started_account_slot_id.clone())
                .flatten()
                .filter(|s| !s.trim().is_empty())
            {
                out.insert(aid, slot_id);
            }
        }
        out
    }

    /// Snapshot `(provider, account_slot_id)` keys across all currently live shims so active
    /// non-default account slots refresh quota on the normal polling interval rather than waiting
    /// for `spare_probe_interval_secs`.
    pub async fn live_provider_account_slots(
        &self,
    ) -> std::collections::HashSet<(ProviderKind, String)> {
        let live_map = self.live_account_slot_map().await;
        if live_map.is_empty() {
            return std::collections::HashSet::new();
        }
        self.try_store(move |s| {
            let mut out = std::collections::HashSet::new();
            for (aid, slot_id) in live_map {
                if let Ok(Some(ag)) = s.get_agent(&aid) {
                    out.insert((ag.provider, slot_id));
                }
            }
            Ok::<_, anyhow::Error>(out)
        })
        .await
        .unwrap_or_default()
    }

    /// Count actively running / initializing non-archived sessions per `(ProviderKind, slot_id)`
    /// so parallel subagents and new conversations spread naturally across healthy accounts.
    pub async fn live_running_counts_by_provider_slot(
        &self,
    ) -> HashMap<(ProviderKind, String), usize> {
        let live_map = self.live_account_slot_map().await;
        self.try_store(move |s| {
            let mut counts: HashMap<(ProviderKind, String), usize> = HashMap::new();
            for ag in s.list_agents_filtered(None, false, true, None)? {
                if !matches!(
                    ag.status,
                    AgentStatus::Running { .. } | AgentStatus::Initializing
                ) {
                    continue;
                }
                let slot_id = live_map
                    .get(&ag.agent_id)
                    .cloned()
                    .or_else(|| ag.account_slot_id().map(ToOwned::to_owned))
                    .unwrap_or_else(|| orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID.to_string());
                *counts.entry((ag.provider, slot_id)).or_insert(0) += 1;
            }
            Ok::<_, anyhow::Error>(counts)
        })
        .await
        .unwrap_or_default()
    }

    /// Release an idle resumable provider runtime without archiving or altering `last_activity_at`/`attention`.
    /// Preserves settled terminal task outcomes (`Idle` -> Finished, `Error` -> Failed) so hibernating an
    /// idle process to save memory NEVER degrades a finished subagent into `Closed` (`Stopped`).
    pub async fn close_idle_runtime(&self, agent_id: &str) -> bool {
        self.close_idle_runtime_guarded_inner(agent_id, None, None, false, false)
            .await
    }

    /// Race-safe conditional idle runtime retirement serialized under `agent_start_lock` and
    /// linearized under `live_agents.write()` -> `unfinalized_prompts.read()` so a concurrent
    /// follow-up prompt can NEVER be killed or overwritten with `Closed`.
    pub(crate) async fn close_idle_runtime_guarded(
        &self,
        agent_id: &str,
        expected_gen: Option<u64>,
        expected_seq: Option<u64>,
        require_resumable: bool,
    ) -> bool {
        self.close_idle_runtime_guarded_inner(
            agent_id,
            expected_gen,
            expected_seq,
            require_resumable,
            require_resumable,
        )
        .await
    }

    /// Cleanup-sweep entry point that always enforces personal-router, heartbeat, finish-sub,
    /// pending-delivery, and account-switch guards even when retiring terminal `Error`/`Closed`
    /// non-resumable runtimes (`require_resumable == false`).
    pub(crate) async fn close_idle_runtime_for_cleanup(
        &self,
        agent_id: &str,
        expected_gen: Option<u64>,
        expected_seq: Option<u64>,
        require_resumable: bool,
    ) -> bool {
        self.close_idle_runtime_guarded_inner(
            agent_id,
            expected_gen,
            expected_seq,
            require_resumable,
            true,
        )
        .await
    }

    async fn close_idle_runtime_guarded_inner(
        &self,
        agent_id: &str,
        expected_gen: Option<u64>,
        expected_seq: Option<u64>,
        require_resumable: bool,
        enforce_cleanup_guards: bool,
    ) -> bool {
        let start_lock = self.agent_start_lock(agent_id).await;
        let _start_guard = start_lock.lock().await;

        let aid_check = agent_id.to_string();
        let store_eligible = self
            .with_store(move |s| {
                let Some(ag) = s.get_agent(&aid_check).ok().flatten() else {
                    return false;
                };
                if ag.archived_at.is_some() || !ag.queued_prompts.is_empty() {
                    return false;
                }
                if enforce_cleanup_guards && ag.is_personal_router() {
                    return false;
                }
                if !matches!(
                    ag.status,
                    AgentStatus::Idle | AgentStatus::Error { .. } | AgentStatus::Closed
                ) {
                    return false;
                }
                if !require_resumable
                    && enforce_cleanup_guards
                    && matches!(ag.status, AgentStatus::Idle)
                {
                    // Never silently evict a healthy Idle runtime without a persistence handle
                    // if its status transitioned back to Idle after sweep snapshotting.
                    if s.get_persistence_ref(&aid_check).ok().flatten().is_none() {
                        return false;
                    }
                }
                if let Some(seq) = expected_seq
                    && ag.latest_seq != seq
                {
                    return false;
                }
                if s.has_any_pending_prompt_dispatch(&aid_check)
                    .unwrap_or(true)
                {
                    return false;
                }
                if require_resumable && s.get_persistence_ref(&aid_check).ok().flatten().is_none() {
                    return false;
                }
                if enforce_cleanup_guards {
                    if s.has_active_heartbeats_for_agent(&aid_check)
                        .unwrap_or(true)
                    {
                        return false;
                    }
                    if s.has_finish_subscriptions_for_caller(&aid_check)
                        .unwrap_or(true)
                    {
                        return false;
                    }
                }
                true
            })
            .await
            .unwrap_or(false);
        if !store_eligible || self.has_pending_human_gates(agent_id).await {
            return false;
        }
        if enforce_cleanup_guards
            && let Some(delivery) = self.message_delivery().await
            && delivery.has_pending(agent_id).await
        {
            return false;
        }

        // Linearization point matching prompt delivery's lock order (`live_agents` ->
        // `unfinalized_prompts`, then `agent_generations`): if a follow-up prompt already entered
        // Phase B it recorded itself in `unfinalized_prompts` and we abort; if it has not yet
        // acquired `live_agents.read()`, bumping generation here forces clean FailedBeforeSend +
        // resume once `_start_guard` releases.
        let removed = {
            let mut live_guard = self.live_agents.write().await;
            let Some(entry) = live_guard.get(agent_id) else {
                return false;
            };
            if let Some(exp_gen) = expected_gen
                && entry.generation != exp_gen
            {
                return false;
            }
            if self
                .slots
                .with_existing_state(agent_id, |st| {
                    st.pending_initial_prompt
                        || st.awaiting_initial_turn_start
                        || (enforce_cleanup_guards && st.account_switch_in_flight)
                })
                .unwrap_or(false)
            {
                return false;
            }
            {
                let tracker = self.unfinalized_prompts.read().await;
                if tracker.has_in_flight_prompt_for_agent(agent_id) {
                    return false;
                }
            }
            let _next_gen = self.bump_generation(agent_id).await;
            live_guard.remove(agent_id)
        };

        let Some(entry) = removed else {
            return false;
        };
        self.unfinalized_prompts
            .write()
            .await
            .clear_live_turn(agent_id);
        let notified = entry.done_notify.notified();
        let _ = entry.cmd_tx.send(DriverCommand::Shutdown).await;
        if tokio::time::timeout(Duration::from_secs(3), notified)
            .await
            .is_err()
        {
            entry.ingest_abort.abort();
        }
        if let Ok(sock) = self.shim_socket_path("a", agent_id) {
            kill_existing_shim(&sock).await;
        }
        kill_existing_shim(&self.legacy_shim_socket_path("agent", agent_id)).await;
        self.clear_pending_requests(agent_id).await;
        self.slots.with_existing_state_mut(agent_id, |st| {
            st.pending_initial_prompt = false;
            st.awaiting_initial_turn_start = false;
        });
        self.keep_awake.mark_agent_idle(agent_id);
        self.subagent_scheduler.release_slot(agent_id);

        let aid = agent_id.to_string();
        if let Ok(Some(updated)) = self
            .with_store(move |s| {
                let _ = Self::clear_permission_attention_in_store(s, &aid);
                s.get_agent(&aid).ok().flatten()
            })
            .await
        {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        true
    }

    pub(super) async fn agent_gate_lock(&self, agent_id: &str) -> Arc<tokio::sync::Mutex<()>> {
        Arc::clone(&self.slots.get_or_create(agent_id).gate_lock)
    }

    pub(super) async fn agent_queue_lock(&self, agent_id: &str) -> Arc<tokio::sync::Mutex<()>> {
        Arc::clone(&self.slots.get_or_create(agent_id).queue_lock)
    }

    async fn prompt_finalize_lock(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> WeakLockHandle<(String, String)> {
        self.prompt_finalize_locks
            .get_or_create((agent_id.to_string(), message_id.to_string()))
    }

    #[cfg(test)]
    pub(crate) async fn attach_mock_live_agent_for_test(
        &self,
        agent_id: &str,
    ) -> mpsc::Receiver<DriverCommand> {
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let generation = self.bump_generation(agent_id).await;
        self.live_agents.write().await.insert(
            agent_id.to_string(),
            LiveAgentEntry {
                generation,
                cmd_tx,
                evt_tx: None,
                done_notify: Arc::new(tokio::sync::Notify::new()),
                ingest_abort: tokio::spawn(async {}).abort_handle(),
                shim_generation_id: String::new(),
                persisted_shim_seq: Arc::new(AtomicU64::new(0)),
                deferred_shim_seq: Arc::new(AtomicU64::new(0)),
                persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
                control_settlement_fence: Arc::new(ControlSettlementFence::new()),
                ingest_progress: Arc::new(AtomicU64::new(0)),
            },
        );
        cmd_rx
    }

    #[cfg(test)]
    pub(crate) fn set_live_account_slot_for_test(&self, agent_id: &str, slot_id: Option<String>) {
        self.slots.with_state_mut(agent_id, |st| {
            st.started_account_slot_id = slot_id;
        });
    }

    pub(super) async fn agent_start_lock(&self, agent_id: &str) -> Arc<tokio::sync::Mutex<()>> {
        Arc::clone(&self.slots.get_or_create(agent_id).start_lock)
    }

    /// Return the latest provider-reported single-call context telemetry observed in-memory
    /// for `agent_id`, if available (caller falls back to persisted SQLite telemetry on restart).
    pub async fn latest_single_call_prompt_tokens(
        &self,
        agent_id: &str,
    ) -> Option<orbit_store::AgentContextTelemetry> {
        self.slots
            .with_existing_state(agent_id, |st| st.last_call_prompt_occupancy)
            .flatten()
    }
}
