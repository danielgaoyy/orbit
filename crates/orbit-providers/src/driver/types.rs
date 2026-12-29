//! Core driver launch configuration, commands, events, and ACP message/quota classifiers.

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use orbit_protocol::{
    ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, BackgroundTaskInfo,
    PlanApprovalAction, PlanApprovalPayload, ProviderKind, ProviderSubagentDescriptor,
    QuestionItem, QuotaSignal, QuotaSignalKind, ReasoningEffort, SessionMode, TimelinePayload,
    ToolCallDetail, ToolCallStatus,
};
use serde::{Deserialize, Serialize};
use tokio::sync::mpsc;

use super::attribution::UncertainPromptDispatch;
use super::receipts::{
    ConfirmUncertainPromptReceipt, ControlCommandReceipt, PermissionDeliveryReceipt,
    PromptDeliveryReceipt, WriteStatusQueryReceipt,
};
use super::rpc_registry::RpcBindingStoreHandle;

/// Connection parameters for injecting Orbit's built-in MCP tool server into a provider session.
#[derive(Debug, Clone)]
pub struct OrbitMcpLaunchSpec {
    pub server_name: String,
    pub http_url: String,
    pub bearer_token: String,
    pub stdio_command: PathBuf,
    pub stdio_args: Vec<String>,
}

/// Persisted still-`Running` tool call from SQLite `timeline_events`,
/// passed into drivers on reattach/resume so historical finished tasks are reconciled cleanly
/// and genuinely still-running foreground/background tools retain their canonical metadata &
/// `call_id` mapping across daemon restarts.
#[derive(Debug, Clone)]
pub struct PersistedBackgroundTask {
    pub call_id: String,
    pub detail: ToolCallDetail,
    pub info: Option<BackgroundTaskInfo>,
}

#[derive(Clone)]
pub struct SessionLaunchConfig {
    pub sandbox: Option<orbit_protocol::SandboxPolicy>,
    pub egress_proxy_url: Option<String>,
    pub agent_id: String,
    pub provider: ProviderKind,
    pub executable: PathBuf,
    pub orbit_exe: PathBuf,
    pub shim_socket: PathBuf,
    /// Resolved private runtime directory (`$ORBIT_HOME/runtime`) for ephemeral per-session files
    /// (such as private `0600` Claude MCP configs).
    pub runtime_dir: PathBuf,
    pub cwd: PathBuf,
    pub extra_dirs: Vec<PathBuf>,
    pub attachments_dir: Option<PathBuf>,
    pub model: Option<String>,
    pub effort: Option<ReasoningEffort>,
    pub fast_mode: bool,
    pub mode: SessionMode,
    pub resume_session_id: Option<String>,
    /// Optional upstream session ID to natively fork from on startup (full-tail forks only).
    /// When unsupported or evicted upstream, drivers fall back cleanly to a fresh session seeded
    /// with `fallback_handoff_context` (unless `native_fork_only` is set).
    pub fork_from_session_id: Option<String>,
    /// When `true` and `fork_from_session_id` is `Some`, exit cleanly without emitting
    /// `SessionInitialized` if native fork is unavailable or returns the parent session ID,
    /// avoiding persisting a blank fallback session before the user sends a prompt.
    pub native_fork_only: bool,
    pub mcp_spec: Option<OrbitMcpLaunchSpec>,
    pub system_prompt_append: Option<String>,
    pub extra_env: HashMap<String, String>,
    /// When `true`, attempt to reattach to an already-running `orbit shim` UDS before spawning.
    pub reattach_existing_shim: bool,
    /// Last consumed `orbit-shim` Stdio frame sequence number (`Attach { after_seq }`) on reattach.
    pub shim_after_seq: Option<u64>,
    /// Lock-free tracker updated by drivers with the latest consumed `orbit-shim` frame sequence.
    pub shim_seq_tracker: Arc<AtomicU64>,
    /// Active foreground `turn_id` persisted in SQLite (`AgentStatus::Running { turn_id }`) when reattaching.
    pub persisted_active_turn_id: Option<String>,
    /// Highest persisted stream segment suffix (`_N`) for `persisted_active_turn_id` when reattaching.
    pub persisted_turn_step_seq: u64,
    /// Open (`streaming == true`) assistant message segments `(item_id, text)` already persisted in
    /// SQLite for the active turn when cold-reattaching a surviving shim, so providers can continue
    /// appending and emit final `streaming: false` rows on `end_turn` (R14-02).
    pub persisted_open_assistant_segments: Vec<(String, String)>,
    /// Driver-deferred busy `Steer`/`Queue`/`Interrupt` prompts persisted in SQLite
    /// `driver_deferred_prompts` that were accepted into a previous driver instance's internal
    /// queues before reaching the upstream peer, rehydrated on cold reattach (R15-01).
    pub persisted_deferred_prompts: Vec<PersistedDeferredPrompt>,
    /// Set of `turn_id`s that ALREADY have a finalized (`streaming == false`) assistant message in
    /// SQLite before cold reattach, so replayed shim frames from already-settled history are
    /// skipped and never re-activate or overwrite settled turns (R17-01).
    pub persisted_settled_turn_ids: std::collections::HashSet<String>,
    /// Additional SQLite reattach provenance context (`settled_through_shim_seq` for R18-03 and
    /// per-`item_id` open-segment provenance for R18-04).
    pub persisted_reattach_state: ReattachPersistenceContext,
    /// Compact conversation handoff context used only if resuming a persisted upstream session fails
    /// because the provider evicted/deleted its local session cache and Orbit falls back to a fresh session.
    pub fallback_handoff_context: Option<String>,
    /// Previously persisted `Running` background task tool calls for reconciliation on startup.
    pub persisted_running_bg_tasks: Vec<PersistedBackgroundTask>,
    /// True when the persisted `AgentStatus` in SQLite was `AgentStatus::Waiting { .. }`.
    pub persisted_bg_wait: bool,
    /// True when the persisted `AgentStatus` in SQLite was `Initializing` (so reattaching a
    /// surviving idle shim transitions cleanly out of `Initializing` back to `Idle`).
    pub persisted_initializing: bool,
    /// Optional ACP registry agent ID when `provider == ProviderKind::Acp`.
    pub acp_agent_id: Option<String>,
    /// Optional pre-resolved `AcpAgentSpec` when `provider == ProviderKind::Acp`.
    pub acp_spec: Option<orbit_protocol::AcpAgentSpec>,
}

impl std::fmt::Debug for SessionLaunchConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SessionLaunchConfig")
            .field("agent_id", &self.agent_id)
            .field("provider", &self.provider)
            .finish_non_exhaustive()
    }
}
/// Origin of a `DriverCommand::SendPrompt` so provider drivers can distinguish human preemption
/// from non-interrupting agent/peer notifications.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PromptOrigin {
    #[default]
    Human,
    Agent,
}

/// Priority bucket for a prompt deferred inside a provider driver's internal in-memory queue
/// while waiting for an active turn or approval gate to settle (R15-01).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeferredPromptPriority {
    InterruptReplacement,
    HumanSteer,
    Queue,
}

impl DeferredPromptPriority {
    pub const fn as_u8(self) -> u8 {
        match self {
            Self::InterruptReplacement => 1,
            Self::HumanSteer => 2,
            Self::Queue => 3,
        }
    }

    pub const fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::InterruptReplacement),
            2 => Some(Self::HumanSteer),
            3 => Some(Self::Queue),
            _ => None,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::InterruptReplacement => "interrupt_replacement",
            Self::HumanSteer => "human_steer",
            Self::Queue => "queue",
        }
    }

    pub fn from_str_lossy(s: &str) -> Self {
        match s {
            "interrupt_replacement" => Self::InterruptReplacement,
            "human_steer" => Self::HumanSteer,
            _ => Self::Queue,
        }
    }
}

/// Driver-deferred prompt loaded from SQLite `driver_deferred_prompts` on cold reattach (R15-01).
#[derive(Debug, Clone)]
pub struct PersistedDeferredPrompt {
    pub message_id: String,
    pub turn_id: String,
    pub priority: DeferredPromptPriority,
    pub prompt: String,
    pub origin: PromptOrigin,
    pub behavior: ActiveTurnBehavior,
    pub message_ids: Vec<String>,
}

/// Already-dispatched follow-up turn paired with its exact `dispatched_after_seq` shim frame
/// boundary (R17-01 / R19-01). Frames with `seq <= dispatched_after_seq` belong strictly to
/// earlier turns and MUST NOT activate this turn.
#[derive(Debug, Clone)]
pub struct AlreadyDispatchedTurn {
    pub prompt: QueuedDriverPrompt,
    pub dispatched_after_seq: u64,
    /// `true` when this turn is already settled in SQLite but its frames strictly AFTER
    /// `confirmed_shim_cursor` remain in the surviving shim ring and are being replayed for
    /// frame-idempotent missing-event recovery (R19-01). Providers activate turn routing via
    /// `TurnActivated` WITHOUT emitting synthetic `StatusChanged(Running)` / `StatusChanged(Idle)`.
    pub historical_recovery: bool,
    /// `true` ONLY when this entry has positive provenance justifying boot-time `Running`
    /// activation at `boot_seq` (e.g., an unsettled `driver_deferred_prompts` row or an active
    /// `pending_prompt_dispatches` row that has NOT been superseded by a newer settlement).
    /// Historical shim-only records on a settled (`Idle`/`Closed`/`Error`/`waiting:*`) agent
    /// MUST NEVER set this to `true`, so frame routing is strictly decoupled from live-turn
    /// boot resurrection.
    pub eligible_for_boot_activation: bool,
}

/// Result returned by [`ReattachReplayRouter::take_turn_for_frame`] when replayed frame `seq`
/// crosses into a dispatched turn (R17-01 / R19-01).
#[derive(Debug, Clone)]
pub struct ReattachTurnSwitch {
    pub prompt: QueuedDriverPrompt,
    pub historical_recovery: bool,
}

/// Per-`item_id` provenance for a preloaded open streaming assistant segment recovered from
/// SQLite / `.jsonl` / replay tail on cold reattach (R18-04 / R19-03 / R21-05).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OpenSegmentReattachProvenance {
    /// Highest same-generation shim frame sequence ALREADY folded into the preloaded segment text
    /// (`0` if unknown / legacy pre-R18 record).
    pub covered_through_shim_seq: u64,
    /// Earliest same-generation shim frame sequence that opened this segment (`0` if unknown /
    /// legacy; falls back to `covered_through_shim_seq` when `0`). Used at boot to distinguish
    /// segments already open at `boot_seq` (which stay active at boot) from post-cursor segments
    /// opened strictly after `boot_seq` (which stay deferred until replay reaches them, R22-02).
    pub first_source_shim_seq: u64,
    /// True when the preloaded text comes from pre-R18 legacy records lacking `(source_shim_seq,
    /// source_shim_gen)`. Used at cold boot to trigger verifiable ring-boundary rebuild when the
    /// surviving shim ring still retains the turn's starting frame; never triggers text heuristics!
    pub has_legacy_unsequenced: bool,
    /// True when an unsequenced pre-R18 legacy open segment cannot be deterministically reconciled
    /// against ring-evicted history (R21-05): the original segment stays preserved open untouched
    /// and post-cursor replay deltas are isolated into `{item_id}__reconcile_replay` (kept open
    /// `streaming: true`) rather than silently dropping or double-concatenating text.
    pub ambiguous_ring_evicted_legacy: bool,
}

impl OpenSegmentReattachProvenance {
    pub fn effective_first_seq(&self) -> u64 {
        if self.first_source_shim_seq > 0 {
            self.first_source_shim_seq
        } else {
            self.covered_through_shim_seq
        }
    }
}

/// Open (`streaming == true`) assistant segment recovered for a specific turn at cold reattach
/// along with its covered shim frame sequence (R21-01 / R22-02).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PersistedOpenSegment {
    pub item_id: String,
    pub text: String,
    pub covered_through_shim_seq: u64,
    #[serde(default)]
    pub first_source_shim_seq: u64,
}

impl PersistedOpenSegment {
    pub fn effective_first_seq(&self) -> u64 {
        if self.first_source_shim_seq > 0 {
            self.first_source_shim_seq
        } else {
            self.covered_through_shim_seq
        }
    }
}

/// Persisted provider-side pending or terminal-resolved permission routing state loaded from
/// SQLite `pending_permission_requests` / `resolved_permission_requests` on cold reattach
/// (R20-03 / R21-03).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PersistedPendingPermission {
    pub request_id: String,
    pub turn_id: Option<String>,
    pub source_shim_seq: u64,
    pub provider_rpc_id_json: String,
    pub provider_routing_json: String,
    /// `true` when this permission request has ALREADY been durably resolved for this shim
    /// generation so lagged-cursor replays reuse the original `request_id` without reopening a
    /// pending gate or minting a second UUID (R21-03).
    #[serde(default)]
    pub resolved: bool,
}

/// Kind of outbound JSON-RPC request persisted across cold reattach (`R34-01`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RpcBindingKind {
    Prompt,
    Control,
}

/// Persisted outbound JSON-RPC binding hydrated into JSON-RPC providers on cold reattach and
/// consulted during legacy-gap suffix verification (`R34-01`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PersistedRpcBinding {
    pub rpc_key: String,
    pub rpc_id_num: i64,
    pub kind: RpcBindingKind,
    pub turn_id: String,
    pub method: String,
    pub resolved_at_shim_seq: u64,
}

/// Persisted durable control-operation sub-item scoped by `(op_id, sub_index)` and bound to a
/// physical shim RPC (`R37-01` / `R37-02` / `R38-03`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct PersistedControlOpItem {
    pub op_id: String,
    pub sub_index: i64,
    pub rpc_key: String,
    pub rpc_id_num: i64,
    pub method: String,
    pub target_field: String,
    pub target_value: String,
    pub request_payload: String,
    pub status: String,
    pub error_message: String,
    pub resolved_at_shim_seq: u64,
}

/// Wire ID encoding format for a persisted runtime control sub-operation (`R38-01` / `R38-03`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ControlOpWireKind {
    /// Standard JSON-RPC 2.0 numeric `"id": N`, `rpc_key = "n:N"`.
    JsonRpc,
    /// Pi RPC string `"id": "pi_cmd_N"`, `rpc_key = "n:N"`.
    Pi,
    /// Claude Code native `"request_id": "ctrl_N"`, `rpc_key = "ctrl_N"`.
    Claude,
}

impl ControlOpWireKind {
    pub const fn as_store_kind(self) -> &'static str {
        match self {
            Self::JsonRpc => "control",
            Self::Pi => "control_pi",
            Self::Claude => "control_claude",
        }
    }
}

/// Atomic settlement outcome returned by [`SessionRpcRegistry::settle_control_op_item`]
/// (`R38-02` / `R38-03` / `R38-04`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlOpSettleOutcome {
    pub item: PersistedControlOpItem,
    pub applied_to_agent: bool,
    pub next_reserved_item: Option<PersistedControlOpItem>,
}

/// Atomic pre-dispatch claim outcome (`R39-01` / `R39-02`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ControlOpDispatchClaim {
    Claimed,
    NotClaimable,
    Superseded {
        newer_op_id: String,
        reason: String,
        next_reserved_item: Option<Box<PersistedControlOpItem>>,
    },
}

/// Durable `0600` peer-confirmed control settlement handoff payload passed to `OrbitStore`
/// whenever a real peer control reply fails its primary SQLite settlement transaction (`R39-04`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlSettlementHandoff {
    pub op_id: String,
    pub sub_index: i64,
    pub rpc_key: String,
    pub frame_seq: u64,
    pub target_field: String,
    pub target_value: String,
    pub status: String,
    pub error_message: String,
}

/// Cached per-`rpc_key` metadata retained in [`SessionRpcRegistry`] so even detached / cold-
/// reattached control responses have complete `(op_id, sub_index, target_field, target_value)`
/// when persisting a `R39-04` handoff record on SQLite failure.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ControlItemMeta {
    pub op_id: String,
    pub sub_index: i64,
    pub target_field: String,
    pub target_value: String,
}

/// Record of a control response whose SQLite settlement transaction failed (`R38-04` / `R39-04`),
/// retained in-memory for in-process retry AND mirrored to the DB-bound `0600` handoff log so
/// process exit during a SQLite outage never loses a peer-confirmed receipt.
#[derive(Debug, Clone)]
pub struct FailedControlSettlement {
    pub op_id: String,
    pub sub_index: i64,
    pub rpc_key: String,
    pub target_field: String,
    pub target_value: String,
    pub status: String,
    pub error_message: String,
    pub frame_seq: Option<u64>,
}

/// Optional read-only offline replay `ShimClient` for `R27-03` post-exit journal recovery
/// without spawning a new child process.
#[derive(Clone)]
pub struct OfflineReplayShimSlot(Arc<std::sync::Mutex<Option<orbit_shim::ShimClient>>>);

impl OfflineReplayShimSlot {
    pub fn new(client: orbit_shim::ShimClient) -> Self {
        Self(Arc::new(std::sync::Mutex::new(Some(client))))
    }

    pub fn take(&self) -> Option<orbit_shim::ShimClient> {
        self.0.lock().ok().and_then(|mut g| g.take())
    }
}

impl std::fmt::Debug for OfflineReplayShimSlot {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("OfflineReplayShimSlot(..)")
    }
}

/// Persisted SQLite provenance context passed into cold-reattaching providers (R18-03 / R18-04 /
/// R19-01 / R19-03 / R19-04 / R20-02 / R20-03 / R21-01 / R21-03 / R27-01 / R27-03).
#[derive(Debug, Clone, Default)]
pub struct ReattachPersistenceContext {
    /// Subset of `settled_turn_ids` whose completion was durably persisted with
    /// `source_shim_seq <= confirmed_shim_cursor` on the same `shim_generation_id` (R19-01).
    /// Settled turns NOT in this set still have frames `> confirmed_shim_cursor` eligible for
    /// idempotent missing-event recovery if present in the shim ring.
    pub settled_within_confirmed_cursor: std::collections::HashSet<String>,
    /// Extra same-generation `DispatchedPromptRecord` hits fetched via `ShimFrame::QueryDispatched`
    /// for keys in `pending_prompt_dispatches` or `driver_deferred_prompts` that aged out of the
    /// 4,096 `AttachAck` snapshot (R19-04).
    pub extra_dispatched_prompts: Vec<orbit_shim::DispatchedPromptRecord>,
    /// Per-`item_id` provenance for `persisted_open_assistant_segments` (R18-04 / R19-03 / R21-05).
    pub open_segment_provenance: HashMap<String, OpenSegmentReattachProvenance>,
    /// Highest confirmed stream segment suffix (`_N`) per `turn_id` with
    /// `source_shim_seq <= confirmed_shim_cursor` (R20-02) so mid-turn recovery after a tool call
    /// continues segment numbering (`_2`, `_3`, ...) without colliding with confirmed `_1`.
    pub persisted_turn_step_seqs: HashMap<String, u64>,
    /// Still-open (`streaming == true`) assistant message segments grouped by `turn_id` so
    /// mid-message recovery on historical turns resumes the exact original `item_id` and
    /// accumulated prefix without truncating or splitting into `_2` (R21-01).
    pub persisted_historical_open_segments: HashMap<String, Vec<PersistedOpenSegment>>,
    /// Active pending permission gates (`resolved == false`) AND same-generation resolved
    /// permission identities (`resolved == true`) surviving cold reattach (R20-03 / R21-03).
    pub persisted_pending_permissions: Vec<PersistedPendingPermission>,
    /// Unverified `'prepared'` prompts whose surviving shim `WriteIdempotencyLedger` still reports
    /// `InFlight` across cold reattach, rehydrated into [`UncertainPromptTracker`] so neither
    /// persisted deferred prompts nor fresh sends dispatch ahead of an in-flight write (R24-01).
    pub in_flight_prompts: Vec<UncertainPromptDispatch>,
    /// Logical `shim_generation_id` bound to this driver session (R27-01 / R27-03).
    pub shim_generation_id: String,
    /// Pre-minted fresh `shim_generation_id` used if `reattach_existing_shim == true` falls back
    /// inside the provider to spawning a fresh shim process (`!is_reattached`) so the provider's
    /// attribution journal header/prefix matches `orbit-daemon`'s reset SQLite generation (R27-03).
    pub fallback_fresh_shim_generation_id: Option<String>,
    /// Persistent directory holding cross-process pending attribution journals keyed by
    /// `(agent_id, shim_generation_id)` (R27-01 / R27-03).
    pub attribution_journal_dir: Option<PathBuf>,
    /// Deterministic filename prefix (`pending_attr_<hash>`) for `(agent_id, shim_generation_id)`
    /// (R27-01 / R27-03).
    pub attribution_journal_prefix: Option<String>,
    /// Deterministic filename prefix for `fallback_fresh_shim_generation_id` when falling back to
    /// a fresh shim (R27-03).
    pub fallback_fresh_attribution_journal_prefix: Option<String>,
    /// Verified persisted attribution journals discovered on cold reattach covering unconfirmed
    /// frames evicted from the 256-frame shim ring (R27-01).
    pub persisted_attribution_journals: Vec<PathBuf>,
    /// Earliest frame sequence present across `persisted_attribution_journals` (`> confirmed_cur`)
    /// so `ReattachReplayRouter` recognizes contiguous coverage before `earliest_buffered_seq`
    /// (R27-01).
    pub persisted_attribution_earliest_seq: Option<u64>,
    /// Highest frame sequence covered by `persisted_attribution_journals` so overlapping frames
    /// arriving from `shim.rx` (`seq <= persisted_attribution_dedup_through_seq`) are skipped
    /// cleanly without double-appending (R27-01).
    pub persisted_attribution_dedup_through_seq: u64,
    /// Unsettled turns with a confirmed irrecoverable frame gap `(missing_from, missing_to)` on
    /// cold reattach; providers MUST NOT publish truncated replies as `streaming = false` (R27-01).
    pub gap_incomplete_turns: HashMap<String, (u64, u64)>,
    /// Per-seq persisted conflict digest constraints (`R30-01`) enforced by Pass-2
    /// [`ReattachJournalRingMerger`] before emitting any frame at those sequence numbers.
    pub required_frame_digests: HashMap<u64, RequiredFrameDigestCheck>,
    /// Optional read-only offline replay `ShimClient` for `R27-03` post-exit journal recovery
    /// without spawning a new child process.
    pub offline_replay_shim: Option<OfflineReplayShimSlot>,
    /// Persisted active prompt and in-flight control JSON-RPC bindings scoped to this physical
    /// `(shim_generation_id, shim_instance_id)` hydrated on cold reattach (`R34-01`).
    pub persisted_rpc_bindings: Vec<PersistedRpcBinding>,
    /// Unsettled (`status = 'dispatched'`) control operation items scoped to this physical
    /// `(shim_generation_id, shim_instance_id)` hydrated on cold reattach (`R37-02`).
    pub persisted_pending_control_ops: Vec<PersistedControlOpItem>,
    /// Durable per-physical-shim monotonic next JSON-RPC request ID watermark (`R35-01`), retained
    /// across settled `shim_rpc_bindings` pruning. `None` indicates a pre-R35 legacy DB upgrade.
    pub persisted_rpc_id_watermark: Option<i64>,
    /// Durable pre-write RPC binding & watermark persistence handle (`R34-01` / `R35-01` / `R35-02`).
    pub rpc_binding_store: Option<RpcBindingStoreHandle>,
    /// `true` when the persisted `agents.status` at cold-reattach boot is foreground-settled
    /// (`Idle`, `Closed`, `Error`, or `Waiting`).
    /// Prevents shim-only historical `DispatchedPromptRecord` entries from resurrecting as live
    /// `Running` at boot when no new frames exist (`reattach_latest_seq <= boot_seq`).
    pub persisted_status_settled_at_boot: bool,
    /// Highest `source_shim_seq` at which a foreground-settling status (`Idle`, `Closed`,
    /// `Error`, or `background_waiting`) was durably persisted for `(agent_id, shim_generation_id)`.
    /// Any shim-only record with `dispatched_after_seq < max_settled_shim_seq` causally predates
    /// settlement and is never eligible for live boot activation.
    pub max_settled_shim_seq: u64,
    /// Turn IDs currently tracked as delivered-but-unfinalized in `pending_prompt_dispatches`
    /// (`state = 'delivered'`) at cold-reattach boot, providing positive dispatch proof even if
    /// the daemon crashed before persisting `StatusChanged(Running)`.
    pub active_pending_dispatch_turn_ids: std::collections::HashSet<String>,
    /// Provider-assigned native turn ID persisted in `turn_lifecycle.provider_turn_id` for
    /// `persisted_active_turn_id` (e.g. Codex `turn/start` / `turn/started` UUIDv7), hydrated on
    /// cold reattach so mid-turn `turn/steer` and `turn/interrupt` work immediately across daemon
    /// restarts without waiting for new stdout frames.
    pub persisted_native_turn_id: Option<String>,
}

/// Digest constraint for a persisted conflict frame seq passed into [`ReattachJournalRingMerger`]
/// so Pass-2 lock-step replay re-enforces [`R30-01`] / [`R31-01`] / [`R31-03`] before emitting any
/// frame at `seq`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RequiredFrameDigestCheck {
    pub expected_sha256: Option<String>,
    pub rejected_sha256s: Vec<String>,
    /// When `true` and both `expected_sha256` and `rejected_sha256s` are empty (e.g. an anonymous
    /// legacy conflict row whose digests cannot be parsed), only an authoritative live-ring frame
    /// (`from_live_ring == true`) is accepted (`R31-01`).
    pub require_live_ring_if_unconstrained: bool,
}

/// Prompt entry held in a provider driver's FIFO queue while waiting for an active turn to settle.
#[derive(Debug, Clone)]
pub struct QueuedDriverPrompt {
    pub turn_id: String,
    pub prompt: String,
    pub message_ids: Vec<String>,
    /// Optional stable human prompt `message_id` (`u_...` / `u_q_...`) preserved until actual
    /// peer dispatch so `DriverEvent::TurnActivated` carries the exact message correlation
    /// (R12-01).
    pub message_id: Option<String>,
}

/// Asynchronous driver startup readiness reported by `ProviderSessionHandle::ready_rx` so callers
/// wait for provider boot handshakes (`initialize`, `session/load`, `set_model`/`set_mode`) BEFORE
/// starting the prompt delivery acknowledgment clock.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DriverReadiness {
    Booting,
    Ready,
    Failed(String),
}

#[derive(Debug, Clone)]
pub enum DriverCommand {
    SendPrompt {
        turn_id: String,
        prompt: String,
        behavior: ActiveTurnBehavior,
        origin: PromptOrigin,
        message_ids: Vec<String>,
        /// Stable client/daemon dispatch identifier for human prompts (`u_...` / `u_q_...`)
        /// forwarded to the driver receiver for idempotent tracking / receipt matching (R8-01).
        message_id: Option<String>,
        /// Optional one-shot receipt acknowledged by the driver receive loop as soon as it
        /// dequeues `SendPrompt` (R9-01).
        delivery_receipt: Option<PromptDeliveryReceipt>,
    },
    /// Confirms that a previously timed-out prompt (`WriteAckTimedOut`) was actually delivered to
    /// the surviving shim (`QueryDispatched == 1`), instructing the live driver to promote its
    /// saved pre-write `(message_id, turn_id, provider_rpc_id)` binding into active turn state
    /// strictly before the daemon finalizes `UserPrompt` (R23-01).
    ConfirmUncertainPrompt {
        turn_id: String,
        message_id: String,
        /// Optional authoritative `dispatched_after_seq` reported by the surviving shim ledger
        /// when delivery was verified (R25-02). When `last_seen_frame_seq < dispatched_after_seq`,
        /// the driver MUST NOT switch `active_turn_id` yet so unread pre-D frames stay on turn A.
        dispatched_after_seq: Option<u64>,
        receipt: Option<ConfirmUncertainPromptReceipt>,
    },
    /// Queries the surviving shim's `WriteIdempotencyLedger` in-band over the live driver's
    /// already-attached `ShimClient` connection (R25-01).
    QueryWriteStatus {
        keys: Vec<String>,
        receipt: WriteStatusQueryReceipt,
    },
    /// Hard user stop: cancels the active turn and drops all pending queued prompts.
    Interrupt,
    /// Cancels only the active foreground turn while preserving queued FIFO notifications/prompts
    /// so the driver drains them immediately once settlement completes.
    InterruptAndDrainQueue,
    SetMode {
        mode: SessionMode,
        ack: Option<ControlCommandReceipt>,
    },
    SetConfig {
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
        ack: Option<ControlCommandReceipt>,
    },
    /// Atomic combined mode + config update (`R36-02`): pre-registers ALL outbound control RPCs
    /// in a single SQLite transaction before writing any bytes to `shim.stdin` and stops on the
    /// first transport error.
    UpdateSettings {
        mode: Option<SessionMode>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
        ack: Option<ControlCommandReceipt>,
    },
    ResolvePermission {
        request_id: String,
        /// `"allow"` | `"allow_always"` | `"deny"`
        decision: String,
        /// Optional wire-delivery receipt resolved strictly AFTER the provider locates the live
        /// pending RPC route and writes the permission response to the surviving shim (R20-03).
        delivery_receipt: Option<PermissionDeliveryReceipt>,
    },
    ResolvePlanApproval {
        request_id: String,
        action: PlanApprovalAction,
        edited_plan_markdown: Option<String>,
        feedback: Option<String>,
        target_mode: SessionMode,
        /// Optional wire-delivery receipt resolved strictly AFTER any required provider
        /// `session/set_mode` acknowledgement and plan-gate response write succeed.
        delivery_receipt: Option<PermissionDeliveryReceipt>,
    },
    AnswerQuestion {
        request_id: String,
        answers: Vec<Vec<String>>,
    },
    Shutdown,
}

impl DriverCommand {
    /// Acknowledges delivery of `DriverCommand::SendPrompt` using its stable `message_id` when a
    /// `PromptDeliveryReceipt` is attached (R9-01 / R11-01).
    pub fn acknowledge_delivery(&self) {
        if let Self::SendPrompt {
            message_id,
            delivery_receipt: Some(receipt),
            ..
        } = self
        {
            receipt.acknowledge(message_id.clone());
        }
    }

    /// Async driver-loop acknowledgment placing `DriverEvent::TurnActivated` onto `evt_tx`
    /// strictly before resolving the one-shot receipt (R11-01).
    pub async fn acknowledge_delivery_on(&self, evt_tx: &mpsc::Sender<DriverEvent>) {
        if let Self::SendPrompt {
            turn_id,
            message_id,
            delivery_receipt: Some(receipt),
            ..
        } = self
        {
            receipt
                .acknowledge_on(message_id.clone(), evt_tx, turn_id)
                .await;
        }
    }
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[allow(clippy::large_enum_variant)]
pub enum DriverEvent {
    /// Internal in-stream FIFO notification emitted when a durable control RPC (`session/set_model`,
    /// `session/set_mode`, `session/set_config_option`, etc.) is confirmed applied by the peer and
    /// atomically settled into SQLite (`R37-01` / `R37-02`), enabling `pre_plan_modes` sync and
    /// `AgentUpdated` broadcast even after caller timeout or daemon cold reattach.
    ControlOperationSettled {
        op_id: String,
        applied_mode: Option<SessionMode>,
    },
    /// Internal in-stream FIFO cursor fence emitted when a control response's SQLite settlement
    /// transaction fails (`R38-04`). Daemon freezes `confirmed_shim_cursor` at `<= frame_seq - 1`
    /// while leaving `shim_rpc_bindings` & `shim_control_operations` intact so recovery replays
    /// from `frame_seq` once the fault clears.
    ControlSettlementFailed {
        op_id: String,
        rpc_key: String,
        frame_seq: u64,
        error: String,
    },
    /// Internal in-stream notification emitted when a previously failed in-process control
    /// settlement subsequently succeeds, lifting the cursor fence at `frame_seq` (`R38-04`).
    ControlSettlementCleared {
        frame_seq: u64,
    },
    /// Internal in-stream FIFO notification binding an active Orbit `turn_id` to its upstream
    /// provider-assigned turn identifier (e.g. Codex `turnId`) so cold reattach after a daemon
    /// restart preserves native mid-turn `turn/steer` and `turn/interrupt` targeting.
    NativeTurnBound {
        turn_id: String,
        native_turn_id: String,
    },
    /// Internal in-stream FIFO turn-boundary barrier emitted onto `evt_tx` when a driver dequeues
    /// and activates a `DriverCommand::SendPrompt`. Guarantees that all prior-turn events already
    /// queued in `evt_tx` are attributed to the prior turn before switching active turn routing
    /// to `turn_id` (R11-01). Never serialized onto client wire protocol.
    TurnActivated {
        turn_id: String,
        message_id: Option<String>,
    },
    /// Internal in-stream FIFO shim-frame start marker emitted onto `evt_tx` immediately BEFORE
    /// any `DriverEvent`s derived from shim frame `seq` so the daemon ingestion consumer can
    /// atomically stamp `(source_shim_seq, source_shim_gen)` onto main `timeline_events`, `.jsonl`,
    /// and `pending_turn_replay_tail` inside the very same SQLite transaction (R18-03 / R18-04).
    ShimFrameBegin {
        seq: u64,
    },
    /// Internal in-stream FIFO shim-frame watermark emitted onto `evt_tx` strictly AFTER all
    /// `DriverEvent`s derived from shim frame `seq` have been enqueued onto `evt_tx`. Treated as
    /// a persistence boundary by the daemon ingestion consumer so `persisted_shim_seq` NEVER
    /// overtakes unconsumed, coalescing, or unflushed-in-memory events (R13-02 / R13-03).
    ShimFrameBoundary {
        seq: u64,
    },
    /// Internal in-stream FIFO metadata emitted immediately before `DriverEvent::PermissionRequest`
    /// carrying the provider's wire RPC identifier & option routing JSON so the daemon can persist
    /// it in SQLite `pending_permission_requests` for deterministic cold-reattach delivery (R20-03).
    /// Never serialized onto client wire protocol.
    PermissionRouteRegistered {
        request_id: String,
        provider_rpc_id_json: String,
        provider_routing_json: String,
    },
    /// Internal in-stream structured integrity/conflict event emitted BEFORE any conflicting frame
    /// enters the provider parser or SQLite timeline (`R29-01` / `R29-03`). Carries exact
    /// `conflict_seq`, `shim_generation_id`, physical `shim_instance_id`, and source SHA-256
    /// digests so the daemon persists exact `[conflict_seq, conflict_seq]` into
    /// `unrecovered_turn_frame_gaps` and propagates any persistence failure fail-closed.
    ReattachFrameConflict {
        conflict_seq: u64,
        shim_generation_id: String,
        shim_instance_id: String,
        journal_sha256: Option<String>,
        live_sha256: Option<String>,
        live_is_authoritative: bool,
        message: String,
    },
    SessionInitialized {
        persistence_ref: String,
        model: Option<String>,
    },
    /// Live session-discovered model catalog (e.g., ACP `models.availableModels` from Hermes).
    SessionModelsUpdated {
        models: Vec<orbit_protocol::ProviderModelSpec>,
    },
    /// Live provider-advertised runtime slash commands (ACP `available_commands_update`,
    /// Claude `init.slash_commands`).
    SessionCommandsUpdated {
        commands: Vec<orbit_protocol::ProviderSlashCommand>,
    },
    /// Provider-advertised session title update (e.g. ACP `session_info_update`).
    SessionTitleUpdated {
        title: String,
    },
    StatusChanged(AgentStatus),
    ThinkingText {
        item_id: String,
        text: String,
    },
    AssistantText {
        item_id: String,
        text: String,
        streaming: bool,
    },
    ToolCall {
        call_id: String,
        status: ToolCallStatus,
        detail: ToolCallDetail,
        background_task: Option<BackgroundTaskInfo>,
    },
    PermissionRequest {
        request_id: String,
        title: String,
        detail: ToolCallDetail,
        allowed_decisions: Vec<String>,
        plan_approval: Option<PlanApprovalPayload>,
    },
    QuestionRequest {
        request_id: String,
        questions: Vec<QuestionItem>,
    },
    Notice {
        level: String,
        message: String,
    },
    ProviderSubagentUpsert(ProviderSubagentDescriptor),
    ProviderSubagentTimeline {
        subagent_id: String,
        payload: TimelinePayload,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        dedupe_key: Option<String>,
    },
    /// Settle stale historical `Running` background-task tool calls in place without appending
    /// out-of-order cards to the latest turn.
    ReconcileBackgroundTasks(Vec<(String, ToolCallStatus)>),
    /// Live single-call context occupancy telemetry observed mid-turn, on attach, or on compaction
    /// (`prompt_tokens == 0` clears stale pre-compaction occupancy) without recording a ledger row.
    ContextTelemetry {
        prompt_tokens: u64,
        context_window_tokens: Option<u64>,
    },
    /// Live mid-turn cumulative token & optional cost update emitted after individual LLM steps.
    /// Does NOT record a billing ledger row; only updates live runtime session telemetry.
    TurnUsageProgress {
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_write_tokens: u64,
        /// Latest single-call prompt token count so live pricing matches settled tier selection.
        #[serde(default)]
        last_call_prompt_tokens: Option<u64>,
        /// Authoritative count of completed LLM inference steps observed so far in this turn.
        #[serde(default)]
        inference_steps: Option<u32>,
        /// Single-call cache hit percentage (`0..=100`) of the latest inference step.
        #[serde(default)]
        last_call_cache_hit_pct: Option<u8>,
        /// Genuine prefix cache resets observed so far in this turn.
        #[serde(default)]
        cache_reset_count: u32,
        #[serde(default)]
        reported_cost_usd: Option<f64>,
        model: Option<String>,
    },
    /// Provider-reported token telemetry for a completed turn.
    TurnUsage {
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_write_tokens: u64,
        /// Instantaneous prompt token count of the most recent single LLM API call in the turn
        /// (distinct from cumulative multi-step turn sums).
        last_call_prompt_tokens: Option<u64>,
        /// Authoritative model context window size reported by the provider, when available.
        context_window_tokens: Option<u64>,
        /// Authoritative count of LLM inference steps in this completed turn, when known.
        #[serde(default)]
        inference_steps: Option<u32>,
        /// Single-call cache hit percentage (`0..=100`) of the latest inference step.
        #[serde(default)]
        last_call_cache_hit_pct: Option<u8>,
        /// Genuine prefix cache resets observed during this turn.
        #[serde(default)]
        cache_reset_count: u32,
        #[serde(default)]
        reported_cost_usd: Option<f64>,
        model: Option<String>,
    },
    /// Provider-reported token telemetry for a native subagent or auxiliary model call,
    /// recorded in `usage_ledger` without altering parent `turn_usage_recorded` or context ring.
    SubagentTurnUsage {
        subagent_id: String,
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_write_tokens: u64,
        #[serde(default)]
        last_call_prompt_tokens: Option<u64>,
        #[serde(default)]
        reported_cost_usd: Option<f64>,
        model: Option<String>,
    },
    /// Authoritative delivery lifecycle transition for queued/dispatched/settled/dropped
    /// agent-originated messages, finish notifications and native mid-turn steers.
    PromptDeliveryUpdated {
        turn_id: String,
        message_ids: Vec<String>,
        status: AgentMessageDeliveryStatus,
        blocking_turn_id: Option<String>,
    },
    Exited {
        code: Option<i32>,
    },
}

/// Minimum previous-step prompt size before a >50% `cache_read` drop counts as a prefix cache
/// reset (avoids false positives on tiny warmups or Gemini's ~2,048-token cache block alignment).
pub const CACHE_RESET_MIN_PRIOR_PROMPT_TOKENS: u64 = 8_192;

/// Provider-agnostic per-step prefix cache tracker.
///
/// Tracks the latest single LLM inference call's cache hit percentage (`0..=100`) and counts
/// genuine prefix cache resets (compaction, model switch, backend eviction) across steps and
/// turns without falsely flagging cold start step 1, large new tool reads, or block-alignment tails.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct StepCacheTracker {
    prev_step_prompt_tokens: Option<u64>,
    last_call_cache_hit_pct: Option<u8>,
    turn_cache_reset_count: u32,
}

impl StepCacheTracker {
    /// Record one completed LLM inference call's uncached input, cache read, and cache write tokens.
    pub fn record_step(&mut self, uncached_input: u64, cache_read: u64, cache_write: u64) {
        let call_prompt = uncached_input
            .saturating_add(cache_read)
            .saturating_add(cache_write);
        if call_prompt == 0 {
            return;
        }
        let had_warm_prior = self
            .prev_step_prompt_tokens
            .is_some_and(|prev| prev >= CACHE_RESET_MIN_PRIOR_PROMPT_TOKENS);
        if let Some(prev_prompt) = self.prev_step_prompt_tokens
            && prev_prompt >= CACHE_RESET_MIN_PRIOR_PROMPT_TOKENS
            && cache_read < prev_prompt / 2
        {
            self.turn_cache_reset_count = self.turn_cache_reset_count.saturating_add(1);
        }
        self.last_call_cache_hit_pct =
            orbit_protocol::compute_step_cache_hit_pct(call_prompt, cache_read, had_warm_prior);
        self.prev_step_prompt_tokens = Some(call_prompt);
    }

    /// Record an explicit context compaction event. Counts as a cache reset when a warm prefix
    /// existed and clears `prev_step_prompt_tokens` so the first post-compaction step is not
    /// double-counted as a second reset.
    pub fn record_compaction(&mut self) {
        if self
            .prev_step_prompt_tokens
            .is_some_and(|prev| prev >= CACHE_RESET_MIN_PRIOR_PROMPT_TOKENS)
        {
            self.turn_cache_reset_count = self.turn_cache_reset_count.saturating_add(1);
        }
        self.prev_step_prompt_tokens = None;
        self.last_call_cache_hit_pct = None;
    }

    /// Peek current turn's `(last_call_cache_hit_pct, turn_cache_reset_count)` for live progress.
    pub fn peek_turn_cache(&self) -> (Option<u8>, u32) {
        (self.last_call_cache_hit_pct, self.turn_cache_reset_count)
    }

    /// Consume current turn's `(last_call_cache_hit_pct, turn_cache_reset_count)` on turn end,
    /// preserving `prev_step_prompt_tokens` across turns so cross-turn evictions/model switches
    /// are detected accurately.
    pub fn take_turn_cache(&mut self) -> (Option<u8>, u32) {
        let pct = self.last_call_cache_hit_pct.take();
        let resets = std::mem::take(&mut self.turn_cache_reset_count);
        (pct, resets)
    }

    /// Clear historical turn counters after reattach replay while keeping the warm prefix baseline.
    pub fn discard_historical_turn(&mut self) {
        self.last_call_cache_hit_pct = None;
        self.turn_cache_reset_count = 0;
    }
}

/// Emit `DriverEvent::TurnActivated` into `evt_tx` right when a deferred/queued/replacement
/// prompt actually begins execution on the provider peer (R12-01).
pub async fn emit_turn_activated(
    evt_tx: &mpsc::Sender<DriverEvent>,
    turn_id: &str,
    message_id: Option<String>,
) {
    let _ = evt_tx
        .send(DriverEvent::TurnActivated {
            turn_id: turn_id.to_string(),
            message_id,
        })
        .await;
}

/// Emits a FIFO `DriverEvent::ShimFrameBegin { seq }` onto `evt_tx` immediately BEFORE processing
/// shim frame `seq` so every derived event knows its originating shim frame sequence (R18-03/04).
pub async fn emit_shim_frame_begin(evt_tx: &mpsc::Sender<DriverEvent>, seq: u64) {
    if seq > 0 {
        let _ = evt_tx.send(DriverEvent::ShimFrameBegin { seq }).await;
    }
}

/// Emits a FIFO `DriverEvent::ShimFrameBoundary { seq }` onto `evt_tx` strictly after every
/// `DriverEvent` produced by shim frame `seq` has been enqueued (R13-02).
pub async fn emit_shim_frame_boundary(evt_tx: &mpsc::Sender<DriverEvent>, seq: u64) {
    if seq > 0 {
        let _ = evt_tx.send(DriverEvent::ShimFrameBoundary { seq }).await;
    }
}

/// Emit `DriverEvent::PromptDeliveryUpdated` when `message_ids` is non-empty.
pub async fn emit_prompt_delivery(
    evt_tx: &mpsc::Sender<DriverEvent>,
    turn_id: &str,
    message_ids: &[String],
    status: AgentMessageDeliveryStatus,
    blocking_turn_id: Option<String>,
) {
    if message_ids.is_empty() {
        return;
    }
    let _ = evt_tx
        .send(DriverEvent::PromptDeliveryUpdated {
            turn_id: turn_id.to_string(),
            message_ids: message_ids.to_vec(),
            status,
            blocking_turn_id,
        })
        .await;
}

/// Emit `Dropped` for all pending queued prompts being discarded on hard `Interrupt` or exit.
pub async fn emit_dropped_queued_prompts(
    evt_tx: &mpsc::Sender<DriverEvent>,
    replacement: Option<QueuedDriverPrompt>,
    queue: &mut VecDeque<QueuedDriverPrompt>,
) {
    if let Some(rep) = replacement {
        emit_prompt_delivery(
            evt_tx,
            &rep.turn_id,
            &rep.message_ids,
            AgentMessageDeliveryStatus::Dropped,
            None,
        )
        .await;
    }
    while let Some(item) = queue.pop_front() {
        emit_prompt_delivery(
            evt_tx,
            &item.turn_id,
            &item.message_ids,
            AgentMessageDeliveryStatus::Dropped,
            None,
        )
        .await;
    }
}

pub struct ProviderSessionHandle {
    pub cmd_tx: mpsc::Sender<DriverCommand>,
    pub evt_tx: mpsc::WeakSender<DriverEvent>,
    pub evt_rx: mpsc::Receiver<DriverEvent>,
    /// Optional startup readiness signal for drivers that perform asynchronous boot handshakes
    /// (`initialize` / `session/load` / initial config sync) inside their actor task before
    /// entering the `cmd_rx.recv()` loop. `None` means the driver is already ready on spawn.
    pub ready_rx: Option<tokio::sync::watch::Receiver<DriverReadiness>>,
    /// `true` ONLY when the provider actually reattached to a surviving shim process (never when
    /// `reattach_existing_shim == true` fell back to spawning a fresh shim; R27-03).
    pub reattached_existing_shim: bool,
    /// Physical `shim_instance_id` reported by the attached/spawned shim's `AttachAck` (R27-03).
    pub shim_instance_id: Option<String>,
    /// Optional post-exit ledger snapshot path advertised by the shim's `AttachAck` (R27-03).
    pub exit_ledger_path: Option<String>,
}

/// Untyped JSON-RPC 2.0 request/response ID (`number` or `string`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(untagged)]
pub enum RpcId {
    Num(i64),
    Str(String),
}

impl RpcId {
    pub fn as_key(&self) -> String {
        match self {
            Self::Num(n) => format!("n:{n}"),
            Self::Str(s) => format!("s:{s}"),
        }
    }
}

/// Shared ACP explicit-message item ID format (`{turn_tag}_{explicit}`, `R33-01`).
/// Used by production ACP drivers (`acp_generic`, `acp_providers`, `antigravity`) and
/// daemon legacy-gap suffix verification so message-ID attribution can never drift.
pub fn format_acp_explicit_message_id(turn_tag: &str, explicit_mid: &str) -> String {
    let tag = if turn_tag.is_empty() {
        "init"
    } else {
        turn_tag
    };
    format!("{tag}_{explicit_mid}")
}

/// Shared ACP implicit-message item ID format (`{prefix}_msg_{turn_tag}_{step_seq}`, `R33-01`).
pub fn format_acp_implicit_message_id(prefix: &str, turn_tag: &str, step_seq: u64) -> String {
    let tag = if turn_tag.is_empty() {
        "init"
    } else {
        turn_tag
    };
    format!("{prefix}_msg_{tag}_{step_seq}")
}

/// Returns `true` when `item_id` matches the implicit ACP message ID format `{prefix}_msg_{turn_tag}_{N}`.
pub fn is_implicit_acp_message_id(prefix: &str, turn_tag: &str, item_id: &str) -> bool {
    let tag = if turn_tag.is_empty() {
        "init"
    } else {
        turn_tag
    };
    let expected_prefix = format!("{prefix}_msg_{tag}_");
    item_id
        .strip_prefix(&expected_prefix)
        .is_some_and(|suffix| !suffix.is_empty() && suffix.parse::<u64>().is_ok())
}

/// Returns `true` when an ACP `session/update` explicit `messageId` maps to `target_item_id`.
pub fn acp_explicit_message_id_matches(
    turn_tag: &str,
    target_item_id: &str,
    explicit_mid: &str,
) -> bool {
    target_item_id == explicit_mid
        || target_item_id == format_acp_explicit_message_id(turn_tag, explicit_mid)
}

/// Shared `acp_generic` text extraction for `agent_message_chunk` / `agent_thought_chunk`.
pub fn extract_acp_generic_chunk_text(update: &serde_json::Value) -> Option<&str> {
    update
        .pointer("/content/text")
        .and_then(serde_json::Value::as_str)
        .filter(|s| !s.is_empty())
}

/// Shared built-in ACP (`acp_providers`) content text extraction across object/string/array forms.
pub fn extract_acp_content_text(update: &serde_json::Value) -> String {
    if let Some(t) = update
        .pointer("/content/text")
        .and_then(serde_json::Value::as_str)
    {
        return t.to_string();
    }
    if let Some(t) = update.get("content").and_then(serde_json::Value::as_str) {
        return t.to_string();
    }
    if let Some(arr) = update.get("content").and_then(serde_json::Value::as_array) {
        let mut out = String::new();
        for item in arr {
            if item.get("type").and_then(serde_json::Value::as_str) == Some("diff") {
                continue;
            }
            if let Some(t) = item
                .get("text")
                .or_else(|| item.pointer("/content/text"))
                .and_then(serde_json::Value::as_str)
            {
                out.push_str(t);
            }
        }
        return out;
    }
    String::new()
}

/// Shared JSON-RPC 2.0 response ownership classification across live, cold-reattach, and legacy
/// gap suffix verification paths (`R34-01`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AcpRpcResponseMatch {
    /// Response belongs to a known in-flight control RPC (`session/set_model`, `session/set_mode`,
    /// `session/set_config_option`, etc.) or to an explicit RPC ID different from the known target
    /// prompt RPC ID. MUST NEVER terminate the active/target prompt or open streaming message!
    NonPromptControl,
    /// Response provably belongs to the target prompt RPC (`id == target_prompt_rpc_key`, OR
    /// carries ACP prompt-exclusive `/result/stopReason` when `target_prompt_rpc_key` is unknown).
    TargetPromptCompletion,
    /// Response carries `id` + `error` (or non-`stopReason` result) whose ownership CANNOT be
    /// proven because `target_prompt_rpc_key` is unknown AND `id` is not in `non_prompt_rpcs`.
    /// - Live/reattach drivers MUST NOT prematurely close the active prompt on `Unattributed`.
    /// - Legacy gap suffix verification MUST fail closed (`None`) on `Unattributed`.
    Unattributed,
}

/// Extracts the canonical [`RpcId::as_key`] string from a JSON-RPC 2.0 message's `"id"` field.
pub fn extract_jsonrpc_id_key(val: &serde_json::Value) -> Option<String> {
    let id_val = val.get("id").filter(|v| !v.is_null())?;
    serde_json::from_value::<RpcId>(id_val.clone())
        .ok()
        .map(|rid| rid.as_key())
}

/// Classifies a JSON-RPC 2.0 response (a message with `id` and without `method`) against the
/// active/target prompt RPC key and known non-prompt control RPC keys (`R34-01` / `R35-01`).
pub fn classify_acp_rpc_response(
    val: &serde_json::Value,
    response_rpc_key: &str,
    target_prompt_rpc_key: Option<&str>,
    non_prompt_rpcs: &std::collections::HashSet<String>,
) -> AcpRpcResponseMatch {
    // R35-01 defense-in-depth: ACP `result.stopReason` is exclusive to `session/prompt` responses.
    // Never let a control RPC swallow a prompt-exclusive `stopReason` completion even in an
    // anomalous pre-upgrade ID collision scenario!
    if val.pointer("/result/stopReason").is_some() {
        if let Some(target_key) = target_prompt_rpc_key {
            if response_rpc_key == target_key {
                return AcpRpcResponseMatch::TargetPromptCompletion;
            }
            return AcpRpcResponseMatch::NonPromptControl;
        }
        return AcpRpcResponseMatch::TargetPromptCompletion;
    }
    if non_prompt_rpcs.contains(response_rpc_key) {
        return AcpRpcResponseMatch::NonPromptControl;
    }
    if let Some(target_key) = target_prompt_rpc_key {
        if response_rpc_key == target_key {
            return AcpRpcResponseMatch::TargetPromptCompletion;
        }
        return AcpRpcResponseMatch::NonPromptControl;
    }
    AcpRpcResponseMatch::Unattributed
}

/// Shared ACP `session/update` attribution & termination decision for a target assistant message
/// segment (`R33-01`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AcpSegmentFrameDecision {
    Append(String),
    Ignore,
    Boundary,
}

/// Classifies an ACP `session/update` payload against `target_item_id` using the EXACT same
/// attribution and segment-closing semantics as production `acp_generic` (`is_generic_acp = true`)
/// and built-in ACP / Antigravity (`is_generic_acp = false`).
pub fn classify_acp_session_update_for_target(
    update: &serde_json::Value,
    turn_tag: &str,
    target_item_id: &str,
    is_generic_acp: bool,
) -> AcpSegmentFrameDecision {
    let Some(kind) = update
        .get("sessionUpdate")
        .and_then(serde_json::Value::as_str)
    else {
        return AcpSegmentFrameDecision::Ignore;
    };
    if is_generic_acp {
        // Exact parity with `acp_generic::handle_generic_acp_update`:
        // `tool_call`/`tool_call_update` (with `toolCallId`) and non-empty `agent_thought_chunk`
        // close ONLY the active IMPLICIT segment (`acp_msg_{turn_tag}_{N}`); explicit
        // `messageId` entries (`{turn_tag}_{explicit}`) stay open across tool/thought events.
        let is_implicit = is_implicit_acp_message_id("acp", turn_tag, target_item_id);
        match kind {
            "agent_thought_chunk" => {
                if extract_acp_generic_chunk_text(update).is_some() && is_implicit {
                    AcpSegmentFrameDecision::Boundary
                } else {
                    AcpSegmentFrameDecision::Ignore
                }
            }
            "tool_call" | "tool_call_update" => {
                if update
                    .get("toolCallId")
                    .and_then(serde_json::Value::as_str)
                    .is_some()
                    && is_implicit
                {
                    AcpSegmentFrameDecision::Boundary
                } else {
                    AcpSegmentFrameDecision::Ignore
                }
            }
            "agent_message_chunk" => {
                let Some(txt) = extract_acp_generic_chunk_text(update) else {
                    return AcpSegmentFrameDecision::Ignore;
                };
                let explicit_opt = update
                    .get("messageId")
                    .and_then(serde_json::Value::as_str)
                    .filter(|s| !s.is_empty());
                let belongs = if is_implicit {
                    explicit_opt.is_none()
                } else {
                    explicit_opt.is_some_and(|em| {
                        acp_explicit_message_id_matches(turn_tag, target_item_id, em)
                    })
                };
                if belongs {
                    AcpSegmentFrameDecision::Append(txt.to_string())
                } else {
                    AcpSegmentFrameDecision::Ignore
                }
            }
            _ => AcpSegmentFrameDecision::Ignore,
        }
    } else {
        // Exact parity with `acp_providers::handle_acp_session_update` & `antigravity`:
        // Both implicit and explicit segments become `active_msg_id` and are finalized by
        // non-empty `agent_thought_chunk`, `tool_call`/`tool_call_update` (non-empty `toolCallId`),
        // or switching to a different explicit `messageId`.
        match kind {
            "agent_thought_chunk" => {
                if !extract_acp_content_text(update).is_empty() {
                    AcpSegmentFrameDecision::Boundary
                } else {
                    AcpSegmentFrameDecision::Ignore
                }
            }
            "tool_call" | "tool_call_update" => {
                if update
                    .get("toolCallId")
                    .and_then(serde_json::Value::as_str)
                    .filter(|s| !s.is_empty())
                    .is_some()
                {
                    AcpSegmentFrameDecision::Boundary
                } else {
                    AcpSegmentFrameDecision::Ignore
                }
            }
            "agent_message_chunk" => {
                let txt = extract_acp_content_text(update);
                if txt.is_empty() {
                    return AcpSegmentFrameDecision::Ignore;
                }
                if let Some(explicit_mid) = update
                    .get("messageId")
                    .and_then(serde_json::Value::as_str)
                    .filter(|s| !s.is_empty())
                    && !acp_explicit_message_id_matches(turn_tag, target_item_id, explicit_mid)
                {
                    return AcpSegmentFrameDecision::Boundary;
                }
                AcpSegmentFrameDecision::Append(txt)
            }
            _ => AcpSegmentFrameDecision::Ignore,
        }
    }
}

/// Parse compact human reset durations such as `Resets in 41h5m50s`, `resets in 2h 30m`,
/// `resets in 45m`, or `resets in 1d 17h` into total seconds.
pub fn parse_human_reset_duration_secs(message: &str) -> Option<u64> {
    let lower = message.to_ascii_lowercase();
    let idx = lower.find("resets in ")?;
    let rest = &lower[idx + "resets in ".len()..];
    let mut total: u64 = 0;
    let mut matched_any = false;
    let mut num_acc: Option<u64> = None;
    let bytes = rest.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let ch = bytes[i] as char;
        if ch.is_ascii_digit() {
            let d = (bytes[i] - b'0') as u64;
            num_acc = Some(num_acc.unwrap_or(0).saturating_mul(10).saturating_add(d));
            i += 1;
            continue;
        }
        if let Some(val) = num_acc.take() {
            let tail = &rest[i..];
            if tail.starts_with("days") {
                total = total.saturating_add(val.saturating_mul(86_400));
                matched_any = true;
                i += 4;
            } else if tail.starts_with("day") {
                total = total.saturating_add(val.saturating_mul(86_400));
                matched_any = true;
                i += 3;
            } else if ch == 'd' {
                total = total.saturating_add(val.saturating_mul(86_400));
                matched_any = true;
                i += 1;
            } else if tail.starts_with("hours") {
                total = total.saturating_add(val.saturating_mul(3_600));
                matched_any = true;
                i += 5;
            } else if tail.starts_with("hour") {
                total = total.saturating_add(val.saturating_mul(3_600));
                matched_any = true;
                i += 4;
            } else if tail.starts_with("hrs") {
                total = total.saturating_add(val.saturating_mul(3_600));
                matched_any = true;
                i += 3;
            } else if tail.starts_with("hr") {
                total = total.saturating_add(val.saturating_mul(3_600));
                matched_any = true;
                i += 2;
            } else if ch == 'h' {
                total = total.saturating_add(val.saturating_mul(3_600));
                matched_any = true;
                i += 1;
            } else if tail.starts_with("minutes") {
                total = total.saturating_add(val.saturating_mul(60));
                matched_any = true;
                i += 7;
            } else if tail.starts_with("minute") {
                total = total.saturating_add(val.saturating_mul(60));
                matched_any = true;
                i += 6;
            } else if tail.starts_with("mins") {
                total = total.saturating_add(val.saturating_mul(60));
                matched_any = true;
                i += 4;
            } else if tail.starts_with("min") {
                total = total.saturating_add(val.saturating_mul(60));
                matched_any = true;
                i += 3;
            } else if ch == 'm' {
                total = total.saturating_add(val.saturating_mul(60));
                matched_any = true;
                i += 1;
            } else if tail.starts_with("seconds") {
                total = total.saturating_add(val);
                matched_any = true;
                i += 7;
            } else if tail.starts_with("second") {
                total = total.saturating_add(val);
                matched_any = true;
                i += 6;
            } else if tail.starts_with("secs") {
                total = total.saturating_add(val);
                matched_any = true;
                i += 4;
            } else if tail.starts_with("sec") {
                total = total.saturating_add(val);
                matched_any = true;
                i += 3;
            } else if ch == 's' {
                total = total.saturating_add(val);
                matched_any = true;
                i += 1;
            } else {
                break;
            }
            continue;
        }
        if ch.is_ascii_whitespace() || ch == ',' {
            i += 1;
            continue;
        }
        break;
    }
    (matched_any && total > 0).then_some(total)
}

/// Detect standalone provider quota exhaustion banners emitted inside finalized assistant text
/// (for example Antigravity ACP emitting `⚠ Individual quota reached. ... Resets in 41h5m50s.`
/// as normal assistant text followed by `Idle`). Strictly bounded to short standalone notices so
/// ordinary engineering prose discussing quota errors never false-triggers failover.
pub fn is_assistant_quota_exhaustion_message(
    provider: ProviderKind,
    text: &str,
) -> Option<QuotaSignal> {
    let trimmed = text.trim();
    if trimmed.is_empty() || trimmed.chars().count() > 500 {
        return None;
    }
    let looks_like_banner = trimmed.starts_with('⚠')
        || trimmed.starts_with("Error:")
        || trimmed.starts_with("error:")
        || trimmed.starts_with("Individual quota reached")
        || trimmed.starts_with("Quota exhausted")
        || trimmed.starts_with("Usage limit reached")
        || trimmed.lines().count() <= 3;
    if !looks_like_banner {
        return None;
    }
    let signal = classify_provider_quota_signal(provider, None, trimmed, None, None);
    (signal.kind == QuotaSignalKind::EntitlementExhausted).then_some(signal)
}

/// Authoritative typed classifier separating transient HTTP 429 burst backoff from true
/// entitlement/quota window depletion and authentication failures.
pub fn classify_provider_quota_signal(
    _provider: ProviderKind,
    status_code: Option<u16>,
    message: &str,
    retry_after_secs: Option<u64>,
    resets_at: Option<chrono::DateTime<chrono::Utc>>,
) -> QuotaSignal {
    let trimmed = message.trim();
    let lower = trimmed.to_ascii_lowercase();
    let inferred_reset_secs = parse_human_reset_duration_secs(trimmed);
    let effective_resets_at = resets_at.or_else(|| {
        inferred_reset_secs
            .and_then(|s| chrono::TimeDelta::try_seconds(s as i64))
            .map(|delta| chrono::Utc::now() + delta)
    });

    let is_auth = matches!(status_code, Some(401 | 403))
        || lower.contains("unauthorized")
        || lower.contains("unauthenticated")
        || lower.contains("authentication")
        || lower.contains("invalid api key")
        || lower.contains("invalid token")
        || lower.contains("expired token")
        || lower.contains("invalid_grant")
        || lower.contains("not logged in")
        || lower.contains("login required")
        || lower.contains("http 401")
        || lower.contains("http 403")
        || lower.contains("status 401")
        || lower.contains("status 403");

    if is_auth
        && !lower.contains("quota")
        && !lower.contains("usage limit")
        && !lower.contains("rate limit")
    {
        return QuotaSignal {
            kind: QuotaSignalKind::AuthRequired,
            status_code,
            retry_after_secs,
            resets_at: effective_resets_at,
            message: trimmed.to_string(),
        };
    }

    let explicit_entitlement_phrase = lower.contains("usage_limit_reached")
        || lower.contains("usage limit reached")
        || lower.contains("individual quota reached")
        || lower.contains("quota reached")
        || lower.contains("quota limit reached")
        || lower.contains("quota exhausted")
        || lower.contains("quota exceeded")
        || lower.contains("out of quota")
        || lower.contains("insufficient_quota")
        || lower.contains("exceeded your current quota")
        || lower.contains("upgrade your subscription to increase your limits")
        || lower.contains("weekly limit")
        || lower.contains("5-hour limit")
        || lower.contains("5h limit")
        || lower.contains("hit your limit")
        || lower.contains("you've reached your")
        || lower.contains("billing hard limit")
        || lower.contains("credits depleted")
        || lower.contains("credit balance is too low");

    let resets_far_ahead = effective_resets_at.is_some_and(|r| {
        let diff_secs = (r - chrono::Utc::now()).num_seconds();
        diff_secs > 600
    });

    if explicit_entitlement_phrase
        || (resets_far_ahead
            && (status_code == Some(429) || lower.contains("limit") || lower.contains("quota")))
    {
        return QuotaSignal {
            kind: QuotaSignalKind::EntitlementExhausted,
            status_code,
            retry_after_secs,
            resets_at: effective_resets_at,
            message: trimmed.to_string(),
        };
    }

    let is_burst = status_code == Some(429)
        || lower.contains("http 429")
        || lower.contains("status 429")
        || lower.contains("too many requests")
        || lower.contains("rate limit")
        || lower.contains("rate_limit")
        || lower.contains("overloaded")
        || lower.contains("try again in")
        || retry_after_secs.is_some_and(|s| s <= 120);

    if is_burst {
        return QuotaSignal {
            kind: QuotaSignalKind::BurstBackoff,
            status_code,
            retry_after_secs,
            resets_at: effective_resets_at,
            message: trimmed.to_string(),
        };
    }

    QuotaSignal {
        kind: QuotaSignalKind::Unknown,
        status_code,
        retry_after_secs,
        resets_at: effective_resets_at,
        message: trimmed.to_string(),
    }
}
