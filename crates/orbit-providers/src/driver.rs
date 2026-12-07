//! Unified Actor interface (`DriverCommand` / `DriverEvent`) shared by Antigravity, Codex, and Claude Code.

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
    /// True when the persisted `AgentStatus` in SQLite was `AutonomousWakeup { source: "waiting:..." }`.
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

/// Disjoint safe positive integer base used when cold-reattaching a pre-R35 database that has no
/// persisted `shim_rpc_id_watermarks` row for the physical shim instance (`R35-01`). Strictly
/// disjoint from baseline fresh (`1..`) and baseline reattach (`1000..`, `100_000..`) ID ranges
/// while staying well inside signed 32-bit integer range (`< i32::MAX`) and JS `MAX_SAFE_INTEGER`.
pub const LEGACY_UPGRADE_REATTACH_RPC_ID_BASE: i64 = 2_000_000;

/// Computes a safe positive integer ID floor strictly disjoint from all baseline fresh (`1..`)
/// and baseline cold-reattach (`1000..`, `100_000..`) ID spaces (`R35-01`).
pub fn compute_legacy_disjoint_reattach_rpc_id_floor() -> i64 {
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let offset = now_ms.rem_euclid(1_000_000) * 1_000;
    LEGACY_UPGRADE_REATTACH_RPC_ID_BASE.saturating_add(offset)
}

/// Synchronous store hook implemented by `orbit-daemon` and invoked via `tokio::task::spawn_blocking`
/// BEFORE writing outbound JSON-RPC prompt/control/handshake requests to shim stdin (`R34-01` /
/// `R35-01` / `R35-02`).
pub trait RpcBindingStore: Send + Sync {
    fn reserve_rpc_id(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
    ) -> Result<i64, String>;

    #[allow(clippy::too_many_arguments)]
    fn reserve_and_persist_rpc_binding(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        kind: RpcBindingKind,
        turn_id: &str,
        method: &str,
    ) -> Result<i64, String>;

    /// Atomically reserves contiguous monotonic RPC IDs and persists ALL requested bindings inside
    /// ONE SQLite transaction (`R36-02`). If any item is rejected, the whole batch rolls back.
    fn reserve_and_persist_rpc_bindings_batch(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        items: &[(RpcBindingKind, &str, &str)],
    ) -> Result<Vec<i64>, String>;

    /// Atomically reserves contiguous monotonic RPC IDs, persists ALL `shim_rpc_bindings` rows,
    /// records durable `shim_control_operations` rows under `op_id`, and advances
    /// `shim_rpc_id_watermarks` inside ONE SQLite transaction (`R36-02` / `R37-01` / `R37-02`).
    fn reserve_and_persist_control_op_batch(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        _op_id: Option<&str>,
        items: &[(RpcBindingKind, &str, &str, &str, &str)],
    ) -> Result<Vec<i64>, String> {
        let plain: Vec<(RpcBindingKind, &str, &str)> = items
            .iter()
            .map(|(k, tid, m, _, _)| (*k, *tid, *m))
            .collect();
        self.reserve_and_persist_rpc_bindings_batch(
            shim_generation_id,
            shim_instance_id,
            min_id,
            &plain,
        )
    }

    /// Full batch reservation with canonical stamped `request_payload` persistence (`R38-01` /
    /// `R38-03`). Each entry in `items` is `(store_kind, turn_id, method, target_field,
    /// target_value, wire_template_json)`. Returns `(allocated_id, rpc_key, stamped_payload)`.
    fn reserve_and_persist_control_op_batch_with_payloads(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        op_id: Option<&str>,
        items: &[(&str, &str, &str, &str, &str, &str)],
    ) -> Result<Vec<(i64, String, String)>, String> {
        let plain: Vec<(RpcBindingKind, &str, &str, &str, &str)> = items
            .iter()
            .map(|(k, tid, m, tf, tv, _)| {
                let kind = if *k == "prompt" {
                    RpcBindingKind::Prompt
                } else {
                    RpcBindingKind::Control
                };
                (kind, *tid, *m, *tf, *tv)
            })
            .collect();
        let ids = self.reserve_and_persist_control_op_batch(
            shim_generation_id,
            shim_instance_id,
            min_id,
            op_id,
            &plain,
        )?;
        Ok(ids
            .into_iter()
            .zip(items)
            .map(|(id, (k, _, _, _, _, tmpl))| {
                let rpc_key = if *k == "control_claude" {
                    format!("ctrl_{id}")
                } else {
                    RpcId::Num(id).as_key()
                };
                (id, rpc_key, (*tmpl).to_string())
            })
            .collect())
    }

    /// Atomically transitions a persisted control sub-item `'reserved' -> 'dispatched'` before
    /// writing bytes to `shim.stdin` (`R38-03`). Returns `Ok(true)` iff this call claimed the
    /// transition (at-most-once guard).
    fn mark_control_op_item_dispatched(
        &self,
        _op_id: &str,
        _sub_index: i64,
    ) -> Result<bool, String> {
        Ok(true)
    }

    /// Atomically checks `R39-01` same-field supersession and claims `(op_id, sub_index)` for
    /// physical dispatch (or `R39-02` crash-before-write resend when `allow_dispatched_resend` is
    /// `true`) inside ONE `IMMEDIATE` transaction.
    fn claim_control_op_item_for_dispatch(
        &self,
        op_id: &str,
        sub_index: i64,
        allow_dispatched_resend: bool,
    ) -> Result<ControlOpDispatchClaim, String> {
        if allow_dispatched_resend || self.mark_control_op_item_dispatched(op_id, sub_index)? {
            Ok(ControlOpDispatchClaim::Claimed)
        } else {
            Ok(ControlOpDispatchClaim::NotClaimable)
        }
    }

    /// Atomically settles a durable `shim_control_operations` item (`applied` | `rejected` |
    /// `write_failed`) and, on `applied`, commits `(target_field, target_value)` onto `agents`
    /// inside ONE `IMMEDIATE` SQLite transaction independent of caller task lifetime (`R37-01` /
    /// `R37-02` / `R38-02` / `R38-03` / `R38-04`).
    #[allow(clippy::too_many_arguments)]
    fn settle_control_op_item(
        &self,
        _shim_generation_id: &str,
        _shim_instance_id: &str,
        _rpc_key: &str,
        _status: &str,
        _error_message: &str,
        _resolved_at_shim_seq: u64,
    ) -> Result<Option<ControlOpSettleOutcome>, String> {
        Ok(None)
    }

    /// Cold-reattach recovery scan (`R38-03`): cancels `'reserved'` items whose prior step already
    /// failed, and returns resumable `'reserved'` items whose prior steps all succeeded.
    fn reconcile_and_list_resumable_control_ops(
        &self,
        _shim_generation_id: &str,
        _shim_instance_id: &str,
    ) -> Result<Vec<PersistedControlOpItem>, String> {
        Ok(Vec::new())
    }

    /// Cold-reattach recovery scan (`R39-01` / `R39-02`): returns BOTH still-`'dispatched'` items
    /// (for physical shim `dispatched_control_ids` verification) AND resumable `'reserved'` items.
    fn reconcile_and_list_pending_control_ops(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Result<(Vec<PersistedControlOpItem>, Vec<PersistedControlOpItem>), String> {
        Ok((
            Vec::new(),
            self.reconcile_and_list_resumable_control_ops(shim_generation_id, shim_instance_id)?,
        ))
    }

    /// Converges all remaining `'dispatched'` (`-> 'write_failed'`) and `'reserved'`
    /// (`-> 'cancelled'`) control ops when the child process exits (`R38-03`).
    fn fail_pending_control_ops_on_exit(
        &self,
        _shim_generation_id: &str,
        _shim_instance_id: &str,
        _error_message: &str,
        _resolved_at_shim_seq: u64,
    ) -> Result<usize, String> {
        Ok(0)
    }

    /// Same as [`Self::fail_pending_control_ops_on_exit`], strictly preserving any `'dispatched'`
    /// `rpc_key` listed in `excluded_rpc_keys` because it already received a peer response saved
    /// to the `0600` `R39-04` handoff log.
    fn fail_pending_control_ops_on_exit_excluding(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        _excluded_rpc_keys: &[String],
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<usize, String> {
        self.fail_pending_control_ops_on_exit(
            shim_generation_id,
            shim_instance_id,
            error_message,
            resolved_at_shim_seq,
        )
    }

    /// Atomically persists a peer-confirmed control settlement receipt into the DB-bound `0600`
    /// handoff log when primary SQLite settlement fails (`R39-04`).
    fn persist_control_settlement_handoff(
        &self,
        _shim_generation_id: &str,
        _shim_instance_id: &str,
        _rec: &ControlSettlementHandoff,
    ) -> Result<(), String> {
        Ok(())
    }

    /// Idempotently replays and reclaims DB-bound `0600` control settlement handoff records for
    /// this agent once SQLite recovers (`R39-04`).
    fn replay_control_settlement_handoff(&self) -> Result<usize, String> {
        Ok(0)
    }

    /// Lists `rpc_key`s of terminal (`applied` / `rejected`) control operations for
    /// `shim_instance_id` whose shim-side `0600` response ledger has not yet been confirmed
    /// reclaimed (`shim_response_reclaimed = 0`; `R41-04`).
    fn list_unreclaimed_settled_control_rpc_keys(
        &self,
        _shim_instance_id: &str,
    ) -> Result<Vec<String>, String> {
        Ok(Vec::new())
    }

    /// Lists ALL `rpc_key`s of terminal (`applied` / `rejected`) control operations for
    /// `shim_instance_id` so reattach can reclaim any orphaned shim response ledger entries
    /// (`R41-04`).
    fn list_settled_control_rpc_keys(
        &self,
        _shim_instance_id: &str,
    ) -> Result<Vec<String>, String> {
        Ok(Vec::new())
    }

    /// Marks `rpc_keys` for `shim_instance_id` as confirmed reclaimed on the shim side (`R41-04`).
    fn mark_control_responses_reclaimed(
        &self,
        _shim_instance_id: &str,
        _rpc_keys: &[String],
    ) -> Result<(), String> {
        Ok(())
    }

    fn persist_exact_rpc_binding(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        binding: &PersistedRpcBinding,
    ) -> Result<(), String>;

    fn delete_rpc_binding(&self, shim_generation_id: &str, shim_instance_id: &str, rpc_key: &str);

    fn mark_rpc_binding_resolved(
        &self,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        resolved_at_shim_seq: u64,
    );
}

#[derive(Clone)]
pub struct RpcBindingStoreHandle(Arc<dyn RpcBindingStore>);

impl RpcBindingStoreHandle {
    pub fn new(store: Arc<dyn RpcBindingStore>) -> Self {
        Self(store)
    }

    pub async fn reserve_rpc_id(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        min_id: i64,
    ) -> Result<i64, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.reserve_rpc_id(&shim_generation_id, &shim_instance_id, min_id)
        })
        .await
        .map_err(|e| format!("rpc id reserve task failed: {e}"))?
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn reserve_and_persist_binding(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        min_id: i64,
        kind: RpcBindingKind,
        turn_id: String,
        method: String,
    ) -> Result<i64, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.reserve_and_persist_rpc_binding(
                &shim_generation_id,
                &shim_instance_id,
                min_id,
                kind,
                &turn_id,
                &method,
            )
        })
        .await
        .map_err(|e| format!("rpc binding persist task failed: {e}"))?
    }

    pub async fn reserve_and_persist_bindings_batch(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        min_id: i64,
        items: Vec<(RpcBindingKind, String, String)>,
    ) -> Result<Vec<i64>, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            let refs: Vec<(RpcBindingKind, &str, &str)> = items
                .iter()
                .map(|(k, tid, m)| (*k, tid.as_str(), m.as_str()))
                .collect();
            inner.reserve_and_persist_rpc_bindings_batch(
                &shim_generation_id,
                &shim_instance_id,
                min_id,
                &refs,
            )
        })
        .await
        .map_err(|e| format!("rpc batch binding persist task failed: {e}"))?
    }

    pub async fn reserve_and_persist_control_op_batch(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        min_id: i64,
        op_id: Option<String>,
        items: Vec<(RpcBindingKind, String, String, String, String)>,
    ) -> Result<Vec<i64>, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            let refs: Vec<(RpcBindingKind, &str, &str, &str, &str)> = items
                .iter()
                .map(|(k, tid, m, tf, tv)| (*k, tid.as_str(), m.as_str(), tf.as_str(), tv.as_str()))
                .collect();
            inner.reserve_and_persist_control_op_batch(
                &shim_generation_id,
                &shim_instance_id,
                min_id,
                op_id.as_deref(),
                &refs,
            )
        })
        .await
        .map_err(|e| format!("rpc control op batch persist task failed: {e}"))?
    }

    pub async fn reserve_and_persist_control_op_batch_with_payloads(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        min_id: i64,
        op_id: Option<String>,
        items: Vec<(String, String, String, String, String, String)>,
    ) -> Result<Vec<(i64, String, String)>, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            let refs: Vec<(&str, &str, &str, &str, &str, &str)> = items
                .iter()
                .map(|(k, tid, m, tf, tv, tmpl)| {
                    (
                        k.as_str(),
                        tid.as_str(),
                        m.as_str(),
                        tf.as_str(),
                        tv.as_str(),
                        tmpl.as_str(),
                    )
                })
                .collect();
            inner.reserve_and_persist_control_op_batch_with_payloads(
                &shim_generation_id,
                &shim_instance_id,
                min_id,
                op_id.as_deref(),
                &refs,
            )
        })
        .await
        .map_err(|e| format!("rpc control op batch persist task failed: {e}"))?
    }

    pub async fn mark_control_op_item_dispatched(
        &self,
        op_id: String,
        sub_index: i64,
    ) -> Result<bool, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.mark_control_op_item_dispatched(&op_id, sub_index)
        })
        .await
        .map_err(|e| format!("rpc control op dispatch mark task failed: {e}"))?
    }

    pub async fn claim_control_op_item_for_dispatch(
        &self,
        op_id: String,
        sub_index: i64,
        allow_dispatched_resend: bool,
    ) -> Result<ControlOpDispatchClaim, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.claim_control_op_item_for_dispatch(&op_id, sub_index, allow_dispatched_resend)
        })
        .await
        .map_err(|e| format!("rpc control op claim task failed: {e}"))?
    }

    pub async fn settle_control_op_item(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        rpc_key: String,
        status: String,
        error_message: String,
        resolved_at_shim_seq: u64,
    ) -> Result<Option<ControlOpSettleOutcome>, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.settle_control_op_item(
                &shim_generation_id,
                &shim_instance_id,
                &rpc_key,
                &status,
                &error_message,
                resolved_at_shim_seq,
            )
        })
        .await
        .map_err(|e| format!("rpc control op settle task failed: {e}"))?
    }

    pub async fn reconcile_and_list_resumable_control_ops(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
    ) -> Result<Vec<PersistedControlOpItem>, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.reconcile_and_list_resumable_control_ops(&shim_generation_id, &shim_instance_id)
        })
        .await
        .map_err(|e| format!("rpc control op reconcile task failed: {e}"))?
    }

    pub async fn reconcile_and_list_pending_control_ops(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
    ) -> Result<(Vec<PersistedControlOpItem>, Vec<PersistedControlOpItem>), String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.reconcile_and_list_pending_control_ops(&shim_generation_id, &shim_instance_id)
        })
        .await
        .map_err(|e| format!("rpc control op pending scan task failed: {e}"))?
    }

    pub async fn fail_pending_control_ops_on_exit_excluding(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        excluded_rpc_keys: Vec<String>,
        error_message: String,
        resolved_at_shim_seq: u64,
    ) -> Result<usize, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.fail_pending_control_ops_on_exit_excluding(
                &shim_generation_id,
                &shim_instance_id,
                &excluded_rpc_keys,
                &error_message,
                resolved_at_shim_seq,
            )
        })
        .await
        .map_err(|e| format!("rpc control op exit-fail task failed: {e}"))?
    }

    pub async fn persist_control_settlement_handoff(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        rec: ControlSettlementHandoff,
    ) -> Result<(), String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.persist_control_settlement_handoff(&shim_generation_id, &shim_instance_id, &rec)
        })
        .await
        .map_err(|e| format!("control settlement handoff persist task failed: {e}"))?
    }

    pub async fn replay_control_settlement_handoff(&self) -> Result<usize, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || inner.replay_control_settlement_handoff())
            .await
            .map_err(|e| format!("control settlement handoff replay task failed: {e}"))?
    }

    pub async fn list_unreclaimed_settled_control_rpc_keys(
        &self,
        shim_instance_id: String,
    ) -> Result<Vec<String>, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.list_unreclaimed_settled_control_rpc_keys(&shim_instance_id)
        })
        .await
        .map_err(|e| format!("list unreclaimed control rpc keys task failed: {e}"))?
    }

    pub async fn list_settled_control_rpc_keys(
        &self,
        shim_instance_id: String,
    ) -> Result<Vec<String>, String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || inner.list_settled_control_rpc_keys(&shim_instance_id))
            .await
            .map_err(|e| format!("list settled control rpc keys task failed: {e}"))?
    }

    pub async fn mark_control_responses_reclaimed(
        &self,
        shim_instance_id: String,
        rpc_keys: Vec<String>,
    ) -> Result<(), String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.mark_control_responses_reclaimed(&shim_instance_id, &rpc_keys)
        })
        .await
        .map_err(|e| format!("mark control responses reclaimed task failed: {e}"))?
    }

    pub async fn fail_pending_control_ops_on_exit(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        error_message: String,
        resolved_at_shim_seq: u64,
    ) -> Result<usize, String> {
        self.fail_pending_control_ops_on_exit_excluding(
            shim_generation_id,
            shim_instance_id,
            Vec::new(),
            error_message,
            resolved_at_shim_seq,
        )
        .await
    }

    pub async fn persist_exact_binding(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        binding: PersistedRpcBinding,
    ) -> Result<(), String> {
        let inner = Arc::clone(&self.0);
        tokio::task::spawn_blocking(move || {
            inner.persist_exact_rpc_binding(&shim_generation_id, &shim_instance_id, &binding)
        })
        .await
        .map_err(|e| format!("rpc binding persist task failed: {e}"))?
    }

    pub async fn delete_binding(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        rpc_key: String,
    ) {
        let inner = Arc::clone(&self.0);
        let _ = tokio::task::spawn_blocking(move || {
            inner.delete_rpc_binding(&shim_generation_id, &shim_instance_id, &rpc_key);
        })
        .await;
    }

    pub async fn mark_resolved(
        &self,
        shim_generation_id: String,
        shim_instance_id: String,
        rpc_key: String,
        resolved_at_shim_seq: u64,
    ) {
        if resolved_at_shim_seq == 0 {
            return;
        }
        let inner = Arc::clone(&self.0);
        let _ = tokio::task::spawn_blocking(move || {
            inner.mark_rpc_binding_resolved(
                &shim_generation_id,
                &shim_instance_id,
                &rpc_key,
                resolved_at_shim_seq,
            );
        })
        .await;
    }
}

impl std::fmt::Debug for RpcBindingStoreHandle {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("RpcBindingStoreHandle(..)")
    }
}

/// Computes the effective `(shim_generation_id, shim_instance_id)` bound to a live driver actor
/// after `spawn` or `reattach` (accounting for fallback-to-fresh-shim generation reset, `R34-01`).
pub fn effective_shim_identity(
    cfg: &SessionLaunchConfig,
    shim: &orbit_shim::ShimClient,
    is_reattached: bool,
) -> (String, String) {
    let use_fallback_fresh = !is_reattached
        && cfg.reattach_existing_shim
        && cfg
            .persisted_reattach_state
            .fallback_fresh_shim_generation_id
            .is_some();
    let sgen = if use_fallback_fresh {
        cfg.persisted_reattach_state
            .fallback_fresh_shim_generation_id
            .clone()
            .unwrap_or_default()
    } else {
        cfg.persisted_reattach_state.shim_generation_id.clone()
    };
    let sinst = shim.shim_instance_id().unwrap_or("").to_string();
    (sgen, sinst)
}

/// Per-actor helper managing strictly monotonic per-physical-shim JSON-RPC request IDs and
/// persisted prompt & in-flight control JSON-RPC bindings across startup, live execution, and
/// cold reattach (`R34-01` / `R35-01` / `R35-02`).
#[derive(Debug, Clone, Default)]
pub struct SessionRpcRegistry {
    shim_generation_id: String,
    shim_instance_id: String,
    store: Option<RpcBindingStoreHandle>,
    turn_prompt_rpcs: HashMap<String, String>,
    control_rpcs: std::collections::HashSet<String>,
    control_target_fields: HashMap<String, String>,
    control_item_meta: HashMap<String, ControlItemMeta>,
    persisted_watermark: Option<i64>,
    max_persisted_rpc_id: i64,
}

impl SessionRpcRegistry {
    pub fn from_session_config(
        cfg: &SessionLaunchConfig,
        shim: &orbit_shim::ShimClient,
        is_reattached: bool,
    ) -> Self {
        let (shim_generation_id, shim_instance_id) =
            effective_shim_identity(cfg, shim, is_reattached);
        let mut turn_prompt_rpcs = HashMap::new();
        let mut control_rpcs = std::collections::HashSet::new();
        let mut control_target_fields = HashMap::new();
        let mut control_item_meta = HashMap::new();
        let mut max_persisted_rpc_id = 0_i64;
        let persisted_watermark = if is_reattached {
            for b in &cfg.persisted_reattach_state.persisted_rpc_bindings {
                max_persisted_rpc_id = max_persisted_rpc_id.max(b.rpc_id_num);
                match b.kind {
                    RpcBindingKind::Prompt => {
                        if !b.turn_id.is_empty() && !b.rpc_key.is_empty() {
                            turn_prompt_rpcs.insert(b.turn_id.clone(), b.rpc_key.clone());
                        }
                    }
                    RpcBindingKind::Control => {
                        if !b.rpc_key.is_empty() {
                            control_rpcs.insert(b.rpc_key.clone());
                        }
                    }
                }
            }
            for op in &cfg.persisted_reattach_state.persisted_pending_control_ops {
                max_persisted_rpc_id = max_persisted_rpc_id.max(op.rpc_id_num);
                if !op.rpc_key.is_empty() {
                    control_rpcs.insert(op.rpc_key.clone());
                    if !op.target_field.is_empty() {
                        control_target_fields.insert(op.rpc_key.clone(), op.target_field.clone());
                    }
                    control_item_meta.insert(
                        op.rpc_key.clone(),
                        ControlItemMeta {
                            op_id: op.op_id.clone(),
                            sub_index: op.sub_index,
                            target_field: op.target_field.clone(),
                            target_value: op.target_value.clone(),
                        },
                    );
                }
            }
            cfg.persisted_reattach_state.persisted_rpc_id_watermark
        } else {
            None
        };
        Self {
            shim_generation_id,
            shim_instance_id,
            store: cfg.persisted_reattach_state.rpc_binding_store.clone(),
            turn_prompt_rpcs,
            control_rpcs,
            control_target_fields,
            control_item_meta,
            persisted_watermark,
            max_persisted_rpc_id,
        }
    }

    pub fn shim_instance_id(&self) -> &str {
        &self.shim_instance_id
    }

    pub fn control_item_meta(&self, rpc_key: &str) -> Option<&ControlItemMeta> {
        self.control_item_meta.get(rpc_key)
    }

    pub fn reset_for_fresh_shim(&mut self, shim: &orbit_shim::ShimClient) {
        self.shim_instance_id = shim.shim_instance_id().unwrap_or("").to_string();
        self.turn_prompt_rpcs.clear();
        self.control_rpcs.clear();
        self.control_target_fields.clear();
        self.control_item_meta.clear();
        self.persisted_watermark = None;
        self.max_persisted_rpc_id = 0;
    }

    /// Computes the safe initial monotonic RPC ID floor (`R35-01`):
    /// - Fresh shim (`!is_reattached`): starts at `fresh_start`.
    /// - Reattached current-format DB (`persisted_watermark = Some(wm)`): resumes strictly at
    ///   `max(wm, reattach_floor, max_binding_id + 1)` so IDs never wrap back to `100_000` after
    ///   settled bindings are pruned.
    /// - Reattached pre-R35 legacy DB (`persisted_watermark = None`): jumps to a disjoint positive
    ///   high-ID space (`>= 2_000_000`, `< i32::MAX`) so new requests can NEVER collide with
    ///   in-flight baseline `1..` / `1000..` / `100_000..` prompts!
    pub fn initial_next_rpc_id(
        &self,
        is_reattached: bool,
        reattach_floor: i64,
        fresh_start: i64,
    ) -> i64 {
        if !is_reattached {
            return fresh_start;
        }
        let binding_floor = self.max_persisted_rpc_id.saturating_add(1);
        if let Some(wm) = self.persisted_watermark {
            wm.max(reattach_floor).max(binding_floor)
        } else {
            compute_legacy_disjoint_reattach_rpc_id_floor()
                .max(reattach_floor)
                .max(binding_floor)
        }
    }

    pub fn prompt_rpc_for_turn(&self, turn_id: &str) -> Option<String> {
        self.turn_prompt_rpcs.get(turn_id).cloned()
    }

    pub fn control_rpcs(&self) -> &std::collections::HashSet<String> {
        &self.control_rpcs
    }

    /// Atomically reserves a strictly monotonic JSON-RPC request ID for non-bound handshake calls
    /// (`initialize`, `session/new`, `session/load`, `thread/start`) and advances
    /// `shim_rpc_id_watermarks` BEFORE writing to shim stdin (`R35-01`).
    pub async fn reserve_rpc_id(&mut self, next_rpc_id: &mut i64) -> Result<i64, String> {
        let min_id = (*next_rpc_id).max(1);
        let allocated = if let Some(ref store) = self.store {
            store
                .reserve_rpc_id(
                    self.shim_generation_id.clone(),
                    self.shim_instance_id.clone(),
                    min_id,
                )
                .await?
        } else {
            min_id
        };
        let next_after = allocated.saturating_add(1);
        *next_rpc_id = next_after;
        self.persisted_watermark = Some(
            self.persisted_watermark
                .map_or(next_after, |w| w.max(next_after)),
        );
        Ok(allocated)
    }

    /// Atomically reserves a strictly monotonic prompt RPC ID and persists its `shim_rpc_bindings`
    /// row + `shim_rpc_id_watermarks` advance inside ONE SQLite transaction BEFORE writing to shim
    /// stdin (`R34-01` / `R35-01`).
    pub async fn allocate_and_persist_prompt_rpc(
        &mut self,
        next_rpc_id: &mut i64,
        turn_id: &str,
        method: &str,
    ) -> Result<(i64, String), String> {
        let min_id = (*next_rpc_id).max(1);
        let allocated = if let Some(ref store) = self.store {
            store
                .reserve_and_persist_binding(
                    self.shim_generation_id.clone(),
                    self.shim_instance_id.clone(),
                    min_id,
                    RpcBindingKind::Prompt,
                    turn_id.to_string(),
                    method.to_string(),
                )
                .await?
        } else {
            min_id
        };
        let key = RpcId::Num(allocated).as_key();
        let next_after = allocated.saturating_add(1);
        *next_rpc_id = next_after;
        self.persisted_watermark = Some(
            self.persisted_watermark
                .map_or(next_after, |w| w.max(next_after)),
        );
        self.max_persisted_rpc_id = self.max_persisted_rpc_id.max(allocated);
        if !turn_id.is_empty() {
            self.turn_prompt_rpcs
                .insert(turn_id.to_string(), key.clone());
        }
        Ok((allocated, key))
    }

    /// Allocates a strictly monotonic new prompt RPC ID (when `reused_rpc_id` is `None`) or
    /// re-persists an exact reused prompt RPC ID on uncertain-write retry (`reused_rpc_id = Some`),
    /// advancing `shim_rpc_id_watermarks` atomically BEFORE writing to shim stdin (`R34-01` / `R35-01`).
    pub async fn allocate_or_reuse_prompt_rpc(
        &mut self,
        next_rpc_id: &mut i64,
        reused_rpc_id: Option<i64>,
        turn_id: &str,
        method: &str,
    ) -> Result<(i64, String), String> {
        if let Some(exact_id) = reused_rpc_id {
            let key = RpcId::Num(exact_id).as_key();
            if let Some(ref store) = self.store {
                store
                    .persist_exact_binding(
                        self.shim_generation_id.clone(),
                        self.shim_instance_id.clone(),
                        PersistedRpcBinding {
                            rpc_key: key.clone(),
                            rpc_id_num: exact_id,
                            kind: RpcBindingKind::Prompt,
                            turn_id: turn_id.to_string(),
                            method: method.to_string(),
                            resolved_at_shim_seq: 0,
                        },
                    )
                    .await?;
            }
            let next_after = exact_id.saturating_add(1);
            *next_rpc_id = (*next_rpc_id).max(next_after);
            self.persisted_watermark = Some(
                self.persisted_watermark
                    .map_or(next_after, |w| w.max(next_after)),
            );
            self.max_persisted_rpc_id = self.max_persisted_rpc_id.max(exact_id);
            if !turn_id.is_empty() {
                self.turn_prompt_rpcs
                    .insert(turn_id.to_string(), key.clone());
            }
            return Ok((exact_id, key));
        }
        self.allocate_and_persist_prompt_rpc(next_rpc_id, turn_id, method)
            .await
    }

    pub async fn rollback_prompt_rpc(&mut self, turn_id: &str, rpc_key: &str) {
        if self.turn_prompt_rpcs.get(turn_id).map(String::as_str) == Some(rpc_key) {
            self.turn_prompt_rpcs.remove(turn_id);
        }
        if let Some(ref store) = self.store {
            store
                .delete_binding(
                    self.shim_generation_id.clone(),
                    self.shim_instance_id.clone(),
                    rpc_key.to_string(),
                )
                .await;
        }
    }

    /// Atomically reserves a strictly monotonic control RPC ID and persists its `shim_rpc_bindings`
    /// row + `shim_rpc_id_watermarks` advance inside ONE SQLite transaction BEFORE writing to shim
    /// stdin (`R34-01` / `R35-01` / `R35-02`). Shared by ALL startup and runtime control RPCs!
    pub async fn allocate_and_persist_control_rpc(
        &mut self,
        next_rpc_id: &mut i64,
        method: &str,
    ) -> Result<(i64, String), String> {
        let min_id = (*next_rpc_id).max(1);
        let allocated = if let Some(ref store) = self.store {
            store
                .reserve_and_persist_binding(
                    self.shim_generation_id.clone(),
                    self.shim_instance_id.clone(),
                    min_id,
                    RpcBindingKind::Control,
                    String::new(),
                    method.to_string(),
                )
                .await?
        } else {
            min_id
        };
        let key = RpcId::Num(allocated).as_key();
        let next_after = allocated.saturating_add(1);
        *next_rpc_id = next_after;
        self.persisted_watermark = Some(
            self.persisted_watermark
                .map_or(next_after, |w| w.max(next_after)),
        );
        self.max_persisted_rpc_id = self.max_persisted_rpc_id.max(allocated);
        self.control_rpcs.insert(key.clone());
        Ok((allocated, key))
    }

    /// Atomically reserves contiguous monotonic RPC IDs and persists ALL control bindings for a
    /// combined settings update inside ONE SQLite transaction BEFORE writing ANY bytes to shim
    /// stdin (`R36-02`). On any rejection, rolls back everything and leaves local registry state
    /// completely untouched.
    pub async fn allocate_and_persist_control_rpcs_batch(
        &mut self,
        next_rpc_id: &mut i64,
        methods: &[&str],
    ) -> Result<Vec<(i64, String)>, String> {
        let wrapped: Vec<(&str, &str, &str)> = methods.iter().map(|m| (*m, "", "")).collect();
        self.allocate_and_persist_control_op_batch(next_rpc_id, None, &wrapped)
            .await
    }

    /// Atomically reserves contiguous monotonic RPC IDs, persists ALL control `shim_rpc_bindings`
    /// rows + optional durable `shim_control_operations` rows under `op_id`, and advances
    /// `shim_rpc_id_watermarks` inside ONE SQLite transaction BEFORE writing ANY bytes to shim
    /// stdin (`R36-02` / `R37-01` / `R37-02`).
    pub async fn allocate_and_persist_control_op_batch(
        &mut self,
        next_rpc_id: &mut i64,
        op_id: Option<&str>,
        items: &[(&str, &str, &str)],
    ) -> Result<Vec<(i64, String)>, String> {
        if items.is_empty() {
            return Ok(Vec::new());
        }
        let min_id = (*next_rpc_id).max(1);
        let allocated_ids = if let Some(ref store) = self.store {
            let owned: Vec<(RpcBindingKind, String, String, String, String)> = items
                .iter()
                .map(|(m, tf, tv)| {
                    (
                        RpcBindingKind::Control,
                        String::new(),
                        (*m).to_string(),
                        (*tf).to_string(),
                        (*tv).to_string(),
                    )
                })
                .collect();
            store
                .reserve_and_persist_control_op_batch(
                    self.shim_generation_id.clone(),
                    self.shim_instance_id.clone(),
                    min_id,
                    op_id.map(ToOwned::to_owned),
                    owned,
                )
                .await?
        } else {
            (0..items.len())
                .map(|i| min_id.saturating_add(i as i64))
                .collect()
        };
        let mut out = Vec::with_capacity(allocated_ids.len());
        let mut max_alloc = 0_i64;
        for id in allocated_ids {
            let key = RpcId::Num(id).as_key();
            max_alloc = max_alloc.max(id);
            self.max_persisted_rpc_id = self.max_persisted_rpc_id.max(id);
            self.control_rpcs.insert(key.clone());
            out.push((id, key));
        }
        if max_alloc > 0 {
            let next_after = max_alloc.saturating_add(1);
            *next_rpc_id = (*next_rpc_id).max(next_after);
            self.persisted_watermark = Some(
                self.persisted_watermark
                    .map_or(next_after, |w| w.max(next_after)),
            );
        }
        Ok(out)
    }

    /// Atomically reserves contiguous monotonic RPC/control IDs, persists ALL `shim_rpc_bindings`
    /// rows + durable `shim_control_operations` rows (`status = 'reserved'` with stamped
    /// `request_payload`), and advances `shim_rpc_id_watermarks` inside ONE `IMMEDIATE` SQLite
    /// transaction BEFORE writing ANY bytes to shim stdin (`R38-01` / `R38-03`).
    pub async fn allocate_and_persist_control_op_batch_with_payloads(
        &mut self,
        next_rpc_id: &mut i64,
        op_id: Option<&str>,
        wire_kind: ControlOpWireKind,
        items: &[(&str, &str, &str, &str)],
    ) -> Result<Vec<(i64, String, String)>, String> {
        if items.is_empty() {
            return Ok(Vec::new());
        }
        let min_id = (*next_rpc_id).max(1);
        let store_kind = wire_kind.as_store_kind();
        let allocated = if let Some(ref store) = self.store {
            let owned: Vec<(String, String, String, String, String, String)> = items
                .iter()
                .map(|(m, tf, tv, tmpl)| {
                    (
                        store_kind.to_string(),
                        String::new(),
                        (*m).to_string(),
                        (*tf).to_string(),
                        (*tv).to_string(),
                        (*tmpl).to_string(),
                    )
                })
                .collect();
            store
                .reserve_and_persist_control_op_batch_with_payloads(
                    self.shim_generation_id.clone(),
                    self.shim_instance_id.clone(),
                    min_id,
                    op_id.map(ToOwned::to_owned),
                    owned,
                )
                .await?
        } else {
            let mut out = Vec::with_capacity(items.len());
            for (idx, (_, _, _, tmpl)) in items.iter().enumerate() {
                let id = min_id.saturating_add(idx as i64);
                let (rpc_key, stamped) = match wire_kind {
                    ControlOpWireKind::Claude => {
                        let key = format!("ctrl_{id}");
                        let mut val = serde_json::from_str::<serde_json::Value>(tmpl)
                            .unwrap_or_else(|_| serde_json::json!({}));
                        if let Some(obj) = val.as_object_mut() {
                            obj.insert("request_id".into(), serde_json::Value::String(key.clone()));
                        }
                        (key, val.to_string())
                    }
                    ControlOpWireKind::Pi => {
                        let key = RpcId::Num(id).as_key();
                        let mut val = serde_json::from_str::<serde_json::Value>(tmpl)
                            .unwrap_or_else(|_| serde_json::json!({}));
                        if let Some(obj) = val.as_object_mut() {
                            obj.insert(
                                "id".into(),
                                serde_json::Value::String(format!("pi_cmd_{id}")),
                            );
                        }
                        (key, val.to_string())
                    }
                    ControlOpWireKind::JsonRpc => {
                        let key = RpcId::Num(id).as_key();
                        let mut val = serde_json::from_str::<serde_json::Value>(tmpl)
                            .unwrap_or_else(|_| serde_json::json!({}));
                        if let Some(obj) = val.as_object_mut() {
                            obj.insert("id".into(), serde_json::json!(id));
                        }
                        (key, val.to_string())
                    }
                };
                out.push((id, rpc_key, stamped));
            }
            out
        };
        let mut max_alloc = 0_i64;
        for (idx, ((id, key, _), (_, tf, tv, _))) in allocated.iter().zip(items.iter()).enumerate()
        {
            max_alloc = max_alloc.max(*id);
            self.max_persisted_rpc_id = self.max_persisted_rpc_id.max(*id);
            self.control_rpcs.insert(key.clone());
            if !tf.is_empty() {
                self.control_target_fields
                    .insert(key.clone(), (*tf).to_string());
            }
            if let Some(oid) = op_id {
                self.control_item_meta.insert(
                    key.clone(),
                    ControlItemMeta {
                        op_id: oid.to_string(),
                        sub_index: idx as i64,
                        target_field: (*tf).to_string(),
                        target_value: (*tv).to_string(),
                    },
                );
            }
        }
        if max_alloc > 0 {
            let next_after = max_alloc.saturating_add(1);
            *next_rpc_id = (*next_rpc_id).max(next_after);
            self.persisted_watermark = Some(
                self.persisted_watermark
                    .map_or(next_after, |w| w.max(next_after)),
            );
        }
        Ok(allocated)
    }

    /// Atomically transitions `(op_id, sub_index)` from `'reserved'` to `'dispatched'` BEFORE
    /// writing bytes to `shim.stdin` (`R38-03`).
    pub async fn mark_control_op_item_dispatched(
        &self,
        op_id: &str,
        sub_index: i64,
    ) -> Result<bool, String> {
        let Some(ref store) = self.store else {
            return Ok(true);
        };
        store
            .mark_control_op_item_dispatched(op_id.to_string(), sub_index)
            .await
    }

    /// Atomically checks `R39-01` same-field supersession and claims `(op_id, sub_index)` for
    /// physical dispatch (or `R39-02` resend when `allow_dispatched_resend == true`).
    pub async fn claim_control_op_item_for_dispatch(
        &self,
        op_id: &str,
        sub_index: i64,
        allow_dispatched_resend: bool,
    ) -> Result<ControlOpDispatchClaim, String> {
        let Some(ref store) = self.store else {
            return Ok(ControlOpDispatchClaim::Claimed);
        };
        store
            .claim_control_op_item_for_dispatch(
                op_id.to_string(),
                sub_index,
                allow_dispatched_resend,
            )
            .await
    }

    /// Atomically settles a persisted `shim_control_operations` item (`applied` | `rejected` |
    /// `write_failed`) and commits confirmed fields to `agents` inside ONE `IMMEDIATE` SQLite
    /// transaction (`R37-01` / `R37-02` / `R38-02` / `R38-03` / `R38-04`).
    pub async fn settle_control_op_item(
        &mut self,
        rpc_key: &str,
        status: &str,
        error_message: &str,
        frame_seq: Option<u64>,
    ) -> Result<Option<ControlOpSettleOutcome>, String> {
        let Some(ref store) = self.store else {
            return Ok(None);
        };
        store
            .settle_control_op_item(
                self.shim_generation_id.clone(),
                self.shim_instance_id.clone(),
                rpc_key.to_string(),
                status.to_string(),
                error_message.to_string(),
                frame_seq.unwrap_or(0),
            )
            .await
    }

    pub async fn reconcile_and_list_resumable_control_ops(
        &self,
    ) -> Result<Vec<PersistedControlOpItem>, String> {
        let Some(ref store) = self.store else {
            return Ok(Vec::new());
        };
        store
            .reconcile_and_list_resumable_control_ops(
                self.shim_generation_id.clone(),
                self.shim_instance_id.clone(),
            )
            .await
    }

    pub async fn reconcile_and_list_pending_control_ops(
        &self,
    ) -> Result<(Vec<PersistedControlOpItem>, Vec<PersistedControlOpItem>), String> {
        let Some(ref store) = self.store else {
            return Ok((Vec::new(), Vec::new()));
        };
        store
            .reconcile_and_list_pending_control_ops(
                self.shim_generation_id.clone(),
                self.shim_instance_id.clone(),
            )
            .await
    }

    pub async fn fail_pending_control_ops_on_exit_excluding(
        &self,
        excluded_rpc_keys: &[String],
        error_message: &str,
        frame_seq: Option<u64>,
    ) -> Result<usize, String> {
        let Some(ref store) = self.store else {
            return Ok(0);
        };
        store
            .fail_pending_control_ops_on_exit_excluding(
                self.shim_generation_id.clone(),
                self.shim_instance_id.clone(),
                excluded_rpc_keys.to_vec(),
                error_message.to_string(),
                frame_seq.unwrap_or(0),
            )
            .await
    }

    pub async fn fail_pending_control_ops_on_exit(
        &self,
        error_message: &str,
        frame_seq: Option<u64>,
    ) -> Result<usize, String> {
        self.fail_pending_control_ops_on_exit_excluding(&[], error_message, frame_seq)
            .await
    }

    pub async fn persist_control_settlement_handoff(&self, rec: ControlSettlementHandoff) {
        if let Some(ref store) = self.store {
            let _ = store
                .persist_control_settlement_handoff(
                    self.shim_generation_id.clone(),
                    self.shim_instance_id.clone(),
                    rec,
                )
                .await;
        }
    }

    pub async fn replay_control_settlement_handoff(&self) -> usize {
        let Some(ref store) = self.store else {
            return 0;
        };
        store.replay_control_settlement_handoff().await.unwrap_or(0)
    }

    pub async fn list_unreclaimed_settled_control_rpc_keys(&self) -> Vec<String> {
        let Some(ref store) = self.store else {
            return Vec::new();
        };
        store
            .list_unreclaimed_settled_control_rpc_keys(self.shim_instance_id.clone())
            .await
            .unwrap_or_default()
    }

    pub async fn list_settled_control_rpc_keys(&self) -> std::collections::HashSet<String> {
        let Some(ref store) = self.store else {
            return std::collections::HashSet::new();
        };
        store
            .list_settled_control_rpc_keys(self.shim_instance_id.clone())
            .await
            .unwrap_or_default()
            .into_iter()
            .collect()
    }

    pub async fn mark_control_responses_reclaimed(&self, rpc_keys: &[String]) {
        if rpc_keys.is_empty() {
            return;
        }
        if let Some(ref store) = self.store {
            let _ = store
                .mark_control_responses_reclaimed(self.shim_instance_id.clone(), rpc_keys.to_vec())
                .await;
        }
    }

    pub fn has_control_rpc(&self, rpc_key: &str) -> bool {
        self.control_rpcs.contains(rpc_key)
    }

    pub fn control_target_field(&self, rpc_key: &str) -> Option<&str> {
        self.control_target_fields.get(rpc_key).map(String::as_str)
    }

    /// Deduplicated crash-safe resumption of a persisted `'reserved'` (or provably unsent
    /// `'dispatched'`) control sub-item (`R38-03` / `R39-01` / `R39-02`):
    /// - Atomically checks `R39-01` same-field supersession before writing a single byte.
    /// - If superseded, atomically cancels the superseded item and advances immediately to any
    ///   subsequent non-superseded `'reserved'` item of the same `op_id`.
    /// - Writes with a deterministic per-physical-instance `control_write_id` (`R39-02`) so the
    ///   physical shim guarantees at-most-once delivery to `child_stdin`.
    pub async fn resume_persisted_control_op_item(
        &mut self,
        shim: &orbit_shim::ShimClient,
        evt_tx: &mpsc::Sender<DriverEvent>,
        item: &PersistedControlOpItem,
        allow_dispatched_resend: bool,
        frame_seq: Option<u64>,
    ) {
        let mut current = item.clone();
        let mut allow_resend = allow_dispatched_resend;
        loop {
            if current.request_payload.trim().is_empty() {
                return;
            }
            match self
                .claim_control_op_item_for_dispatch(&current.op_id, current.sub_index, allow_resend)
                .await
            {
                Ok(ControlOpDispatchClaim::Claimed) => break,
                Ok(ControlOpDispatchClaim::NotClaimable) => return,
                Ok(ControlOpDispatchClaim::Superseded {
                    next_reserved_item, ..
                }) => {
                    self.remove_control_rpc_local(&current.rpc_key);
                    if let Some(next) = next_reserved_item {
                        current = *next;
                        allow_resend = false;
                        continue;
                    }
                    return;
                }
                Err(err) => {
                    let _ = evt_tx
                        .send(DriverEvent::Notice {
                            level: "warning".into(),
                            message: format!(
                                "Failed to mark resumed control op {} step {} dispatched: {err}",
                                current.op_id, current.sub_index
                            ),
                        })
                        .await;
                    return;
                }
            }
        }
        self.control_rpcs.insert(current.rpc_key.clone());
        if !current.target_field.is_empty() {
            self.control_target_fields
                .insert(current.rpc_key.clone(), current.target_field.clone());
        }
        self.control_item_meta.insert(
            current.rpc_key.clone(),
            ControlItemMeta {
                op_id: current.op_id.clone(),
                sub_index: current.sub_index,
                target_field: current.target_field.clone(),
                target_value: current.target_value.clone(),
            },
        );
        let cwid = control_write_idempotency_key(
            &self.shim_instance_id,
            &current.op_id,
            current.sub_index,
            &current.rpc_key,
        );
        if let Err(err) = write_control_to_shim_idempotent(
            shim,
            &cwid,
            &current.rpc_key,
            current.request_payload.clone(),
        )
        .await
        {
            let msg = format!("failed to resume {} to shim stdin: {err}", current.method);
            if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                let _ = self
                    .settle_control_op_item(&current.rpc_key, "write_failed", &msg, frame_seq)
                    .await;
                self.rollback_control_rpc(&current.rpc_key).await;
            }
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "warning".into(),
                    message: format!("Failed to resume control {}: {msg}", current.method),
                })
                .await;
        }
    }

    /// Allocates a strictly monotonic new control RPC ID (when `reused_rpc_id` is `None`) or
    /// re-persists an exact reused control RPC ID on uncertain-write retry (`R36-03`).
    pub async fn allocate_or_reuse_control_rpc(
        &mut self,
        next_rpc_id: &mut i64,
        reused_rpc_id: Option<i64>,
        method: &str,
    ) -> Result<(i64, String), String> {
        if let Some(exact_id) = reused_rpc_id {
            let key = RpcId::Num(exact_id).as_key();
            if let Some(ref store) = self.store {
                store
                    .persist_exact_binding(
                        self.shim_generation_id.clone(),
                        self.shim_instance_id.clone(),
                        PersistedRpcBinding {
                            rpc_key: key.clone(),
                            rpc_id_num: exact_id,
                            kind: RpcBindingKind::Control,
                            turn_id: String::new(),
                            method: method.to_string(),
                            resolved_at_shim_seq: 0,
                        },
                    )
                    .await?;
            }
            let next_after = exact_id.saturating_add(1);
            *next_rpc_id = (*next_rpc_id).max(next_after);
            self.persisted_watermark = Some(
                self.persisted_watermark
                    .map_or(next_after, |w| w.max(next_after)),
            );
            self.max_persisted_rpc_id = self.max_persisted_rpc_id.max(exact_id);
            self.control_rpcs.insert(key.clone());
            return Ok((exact_id, key));
        }
        self.allocate_and_persist_control_rpc(next_rpc_id, method)
            .await
    }

    pub async fn rollback_control_rpc(&mut self, rpc_key: &str) {
        self.control_rpcs.remove(rpc_key);
        self.control_target_fields.remove(rpc_key);
        if let Some(ref store) = self.store {
            store
                .delete_binding(
                    self.shim_generation_id.clone(),
                    self.shim_instance_id.clone(),
                    rpc_key.to_string(),
                )
                .await;
        }
    }

    pub async fn consume_control_rpc(&mut self, rpc_key: &str, frame_seq: Option<u64>) -> bool {
        if self.control_rpcs.remove(rpc_key) {
            self.control_target_fields.remove(rpc_key);
            self.mark_rpc_resolved(rpc_key, frame_seq).await;
            return true;
        }
        false
    }

    pub fn remove_control_rpc_local(&mut self, rpc_key: &str) -> bool {
        self.control_target_fields.remove(rpc_key);
        self.control_rpcs.remove(rpc_key)
    }

    pub async fn mark_rpc_resolved(&self, rpc_key: &str, frame_seq: Option<u64>) {
        if let (Some(store), Some(seq)) = (self.store.as_ref(), frame_seq)
            && seq > 0
        {
            store
                .mark_resolved(
                    self.shim_generation_id.clone(),
                    self.shim_instance_id.clone(),
                    rpc_key.to_string(),
                    seq,
                )
                .await;
        }
    }

    pub fn classify_response(
        &self,
        val: &serde_json::Value,
        response_rpc_key: &str,
        active_prompt_rpc_key: Option<&str>,
    ) -> AcpRpcResponseMatch {
        classify_acp_rpc_response(
            val,
            response_rpc_key,
            active_prompt_rpc_key,
            &self.control_rpcs,
        )
    }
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
    /// (`Idle`, `Closed`, `Error`, or `AutonomousWakeup { waiting:* }`).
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

/// Computes effective earliest replayable frame sequence across surviving shim ring + persisted
/// attribution journals (R27-01).
pub fn effective_reattach_earliest_seq(
    shim_earliest_buffered_seq: u64,
    persisted_earliest_seq: Option<u64>,
) -> u64 {
    match (shim_earliest_buffered_seq, persisted_earliest_seq) {
        (0, Some(p)) => p,
        (s, Some(p)) if p > 0 => s.min(p),
        (s, _) => s,
    }
}

/// Shared tracker of same-generation resolved permission identities across all 6 providers so
/// lagged-cursor replays of already-settled permission frames NEVER mint a second UUID or reopen
/// a pending gate (R21-03).
#[derive(Debug, Default, Clone)]
pub struct ResolvedPermissionTracker {
    entries: Vec<(String, u64, String)>,
}

impl ResolvedPermissionTracker {
    pub fn record(
        &mut self,
        provider_rpc_id_json: String,
        source_shim_seq: u64,
        request_id: String,
    ) {
        if provider_rpc_id_json.is_empty()
            || provider_rpc_id_json == "null"
            || request_id.is_empty()
        {
            return;
        }
        if self.entries.iter().any(|(rpc, sseq, rid)| {
            rpc == &provider_rpc_id_json && *sseq == source_shim_seq && rid == &request_id
        }) {
            return;
        }
        if self.entries.len() >= 4096 {
            self.entries.remove(0);
        }
        self.entries
            .push((provider_rpc_id_json, source_shim_seq, request_id));
    }

    pub fn lookup_resolved(
        &self,
        provider_rpc_id_json: &str,
        frame_seq: Option<u64>,
    ) -> Option<&str> {
        if provider_rpc_id_json.is_empty() || provider_rpc_id_json == "null" {
            return None;
        }
        let fseq = frame_seq.unwrap_or(0);
        self.entries
            .iter()
            .rev()
            .find(|(rpc, sseq, _)| {
                rpc == provider_rpc_id_json && (*sseq == 0 || fseq == 0 || *sseq == fseq)
            })
            .map(|(_, _, rid)| rid.as_str())
    }
}

/// Writes a permission resolution JSON response to `shim`, strictly requiring a real
/// `WriteStdinAck` from `orbit-shim` after `child_stdin.write_all + flush` AND attaching a stable
/// `perm:{request_id}` idempotency key + decision metadata whenever `require_confirmed_ack` is
/// `true` (all daemon-initiated resolutions with a delivery receipt, R21-02 / R22-03 / R22-04 /
/// R22-05). Fails fast BEFORE writing a single byte when attached to a pre-R22 baseline shim that
/// does not advertise `write_stdin_ack_supported` in `AttachAck`.
pub fn permission_write_idempotency_key(request_id: &str) -> String {
    format!("perm:{}", request_id.trim())
}

pub async fn write_permission_response_to_shim(
    shim: &orbit_shim::ShimClient,
    request_id: &str,
    decision_meta: &str,
    line: String,
    require_confirmed_ack: bool,
) -> Result<bool, orbit_shim::ShimError> {
    if require_confirmed_ack {
        shim.write_stdin_line_confirmed_idempotent(
            line,
            Some(permission_write_idempotency_key(request_id)),
            None,
            Some(decision_meta.to_string()),
            std::time::Duration::from_secs(4),
        )
        .await
    } else {
        shim.write_stdin_line(line).await.map(|()| false)
    }
}

/// Writes an outbound prompt JSON line to `shim` across all 6 providers (R22-01 / R22-03 / R22-05):
/// - On candidate shims advertising `write_stdin_ack_supported` in `AttachAck`, strictly requires a
///   real `WriteStdinAck` confirming `child_stdin.write_all + flush` so broken pipes (`BrokenPipe`
///   / `child_stdin_broken`) NEVER silently swallow prompts or clear queues;
/// - On pre-R22 shims or raw mock test sockets without `WriteStdinAck` support, falls back to
///   `write_stdin_line_idempotent` without hanging.
pub async fn write_prompt_to_shim(
    shim: &orbit_shim::ShimClient,
    line: String,
    idempotency_key: Option<String>,
    turn_id: Option<String>,
) -> Result<bool, orbit_shim::ShimError> {
    if shim.supports_write_stdin_ack() {
        shim.write_stdin_line_confirmed_idempotent(
            line,
            idempotency_key,
            turn_id,
            None,
            std::time::Duration::from_secs(4),
        )
        .await
    } else {
        shim.write_stdin_line_idempotent(line, idempotency_key, turn_id)
            .await
            .map(|()| false)
    }
}

/// Builds the deterministic per-physical-shim control write idempotency key (`R39-02`) binding
/// `(shim_instance_id, op_id, sub_index, rpc_key)` so `orbit-shim` deduplicates crash-before-write
/// or timeout retries with exact-once physical stdin delivery.
pub fn control_write_idempotency_key(
    shim_instance_id: &str,
    op_id: &str,
    sub_index: i64,
    rpc_key: &str,
) -> String {
    format!(
        "ctrl:{}:{}:{}:{}",
        shim_instance_id.trim(),
        op_id.trim(),
        sub_index,
        rpc_key.trim()
    )
}

/// Writes an outbound runtime control JSON-RPC line to the supervised child process, requiring a
/// real `ShimFrame::WriteStdinAck` (`write_ack_id = Some(...)`) confirming
/// `child_stdin.write_all` + `flush` on candidate shims (`R37-01`). Falls back to `write_stdin_line`
/// only on legacy/mock sockets that do not advertise `write_stdin_ack_supported`.
pub async fn write_control_to_shim(
    shim: &orbit_shim::ShimClient,
    line: String,
) -> Result<(), orbit_shim::ShimError> {
    if shim.supports_write_stdin_ack() {
        shim.write_stdin_line_confirmed(line, std::time::Duration::from_secs(4))
            .await
    } else {
        shim.write_stdin_line(line).await
    }
}

/// Writes an outbound runtime control line tagged with BOTH a stable per-physical-instance
/// `control_write_id` (`R39-02` / `R40-01`) and `control_rpc_key` (`R40-03`) so `orbit-shim`:
/// 1. Persists the write key (`0600`) after `write_all + flush` and deduplicates across disk
///    fallback beyond the 65,536 memory window;
/// 2. Persists any matching peer stdout control response (`0600`) across replay-ring eviction and
///    offline `exit 0` until `orbit-daemon` commits SQLite and acknowledges reclamation.
pub async fn write_control_to_shim_idempotent(
    shim: &orbit_shim::ShimClient,
    control_write_id: &str,
    control_rpc_key: &str,
    line: String,
) -> Result<(), orbit_shim::ShimError> {
    if shim.supports_write_stdin_ack() {
        let rk = control_rpc_key.trim();
        let rk_opt = (!rk.is_empty()).then_some(rk);
        shim.write_control_line_confirmed_with_rpc_key(
            control_write_id,
            rk_opt,
            line,
            std::time::Duration::from_secs(4),
        )
        .await
        .map(|_| ())
    } else {
        shim.write_stdin_line(line).await
    }
}

/// Re-exported canonical peer runtime-control stdout response extractor shared with `orbit-shim`
/// (`R39-03` / `R39-04` / `R40-03`).
pub use orbit_shim::extract_control_rpc_response_from_stdout_line;

/// Formats a JSON-RPC 2.0 `error` object returned by a peer for a control RPC (`R37-01`).
pub fn format_jsonrpc_control_error(method: &str, err_val: &serde_json::Value) -> String {
    let code = err_val.get("code").and_then(|v| v.as_i64());
    let msg = err_val
        .get("message")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .unwrap_or_else(|| err_val.to_string());
    match code {
        Some(c) => format!("{method} rejected ({c}): {msg}"),
        None => format!("{method} rejected: {msg}"),
    }
}

/// Single step inside a non-blocking, event-driven runtime control batch (`R37-01` / `R37-02` /
/// `R38-03`).
pub struct PendingControlStep<E> {
    pub sub_index: i64,
    pub rpc_id: i64,
    pub rpc_key: String,
    pub method: String,
    pub target_field: String,
    pub req_line: String,
    pub effect: E,
}

/// In-flight multi-step runtime control batch awaiting peer responses in the provider actor's
/// `tokio::select!` loop (`R37-01` / `R37-02` / `R38-02` / `R38-03` / `R39-01`).
pub struct PendingControlBatch<E> {
    pub op_id: String,
    pub ack: ControlCommandReceipt,
    pub current: PendingControlStep<E>,
    pub remaining: std::collections::VecDeque<PendingControlStep<E>>,
    pub applied: ControlAppliedFields,
    pub persisted: ControlPersistedFields,
    pub superseded_errors: Vec<String>,
    pub local_only_mode: Option<SessionMode>,
    pub local_only_flag: bool,
}

/// Returns `true` only when `seq` is strictly below every failed control-settlement frame sequence
/// fence (`R38-04`), ensuring neither `shim_seq_tracker` nor `ShimFrameBoundary` advances past an
/// unsettled control response frame.
pub fn can_flush_frame_boundary(seq: u64, failed: &[FailedControlSettlement]) -> bool {
    failed
        .iter()
        .filter_map(|f| f.frame_seq)
        .filter(|fseq| *fseq > 0)
        .all(|fseq| seq < fseq)
}

/// Records a failed SQLite control settlement into `failed`, deduplicating by `rpc_key` and
/// retaining the earliest non-zero `frame_seq`. Returns `true` on first insertion.
pub fn record_failed_control_settlement(
    failed: &mut Vec<FailedControlSettlement>,
    entry: FailedControlSettlement,
) -> bool {
    if let Some(existing) = failed.iter_mut().find(|f| f.rpc_key == entry.rpc_key) {
        if let Some(new_seq) = entry.frame_seq
            && new_seq > 0
        {
            existing.frame_seq = Some(
                existing
                    .frame_seq
                    .filter(|s| *s > 0)
                    .map_or(new_seq, |old| old.min(new_seq)),
            );
        }
        return false;
    }
    failed.push(entry);
    true
}

/// Atomically claims the earliest non-superseded step `'reserved' -> 'dispatched'` BEFORE writing
/// to `shim.stdin` with deterministic `control_write_id`, parks the batch in
/// `pending_control_batches`, or cancels remaining `'reserved'` steps on definite failure
/// (`R38-03` / `R39-01` / `R39-02`).
#[allow(clippy::too_many_arguments)]
pub async fn dispatch_control_batch_first_step<E>(
    provider_label: &str,
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    rpc_registry: &mut SessionRpcRegistry,
    pending_control_batches: &mut HashMap<String, PendingControlBatch<E>>,
    mut steps: VecDeque<PendingControlStep<E>>,
    ack: ControlCommandReceipt,
    local_only_mode: Option<SessionMode>,
    local_only_flag: bool,
) {
    if steps.is_empty() {
        ack.send(ControlCommandOutcome::applied_local_only());
        return;
    }
    let op_id = ack.op_id().to_string();
    let mut superseded_errors: Vec<String> = Vec::new();
    let first = loop {
        let Some(candidate) = steps.pop_front() else {
            let msg = if superseded_errors.is_empty() {
                format!("{provider_label} control op {op_id} had no dispatchable steps")
            } else {
                superseded_errors.join("; ")
            };
            ack.send(ControlCommandOutcome::Rejected { error: msg });
            return;
        };
        match rpc_registry
            .claim_control_op_item_for_dispatch(&op_id, candidate.sub_index, false)
            .await
        {
            Ok(ControlOpDispatchClaim::Claimed) => break candidate,
            Ok(ControlOpDispatchClaim::Superseded { reason, .. }) => {
                rpc_registry.remove_control_rpc_local(&candidate.rpc_key);
                superseded_errors.push(reason);
                continue;
            }
            Ok(ControlOpDispatchClaim::NotClaimable) => {
                let msg = format!(
                    "{provider_label} control op {op_id} step {} was not in reserved state",
                    candidate.sub_index
                );
                rpc_registry.remove_control_rpc_local(&candidate.rpc_key);
                for rem in steps {
                    rpc_registry.remove_control_rpc_local(&rem.rpc_key);
                }
                ack.send(ControlCommandOutcome::Rejected { error: msg });
                return;
            }
            Err(err) => {
                let msg = format!(
                    "failed to mark {provider_label} {} dispatched: {err}",
                    candidate.method
                );
                let _ = rpc_registry
                    .settle_control_op_item(&candidate.rpc_key, "write_failed", &msg, None)
                    .await;
                rpc_registry.rollback_control_rpc(&candidate.rpc_key).await;
                for rem in steps {
                    rpc_registry.rollback_control_rpc(&rem.rpc_key).await;
                }
                let _ = evt_tx
                    .send(DriverEvent::Notice {
                        level: "warning".into(),
                        message: format!(
                            "Failed to dispatch {provider_label} {}: {msg}",
                            candidate.method
                        ),
                    })
                    .await;
                ack.send(ControlCommandOutcome::Rejected { error: msg });
                return;
            }
        }
    };
    let cwid = control_write_idempotency_key(
        rpc_registry.shim_instance_id(),
        &op_id,
        first.sub_index,
        &first.rpc_key,
    );
    if let Err(err) =
        write_control_to_shim_idempotent(shim, &cwid, &first.rpc_key, first.req_line.clone()).await
    {
        let msg = format!(
            "failed to send {} to shim stdin: {err} (op_id={op_id})",
            first.method
        );
        if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
            let _ = rpc_registry
                .settle_control_op_item(&first.rpc_key, "write_failed", &msg, None)
                .await;
            rpc_registry.rollback_control_rpc(&first.rpc_key).await;
            for rem in steps {
                rpc_registry.remove_control_rpc_local(&rem.rpc_key);
            }
        }
        let _ = evt_tx
            .send(DriverEvent::Notice {
                level: "warning".into(),
                message: format!("Failed to send {provider_label} {}: {msg}", first.method),
            })
            .await;
        ack.send(ControlCommandOutcome::Rejected { error: msg });
        return;
    }
    let first_key = first.rpc_key.clone();
    pending_control_batches.insert(
        first_key,
        PendingControlBatch {
            op_id,
            ack,
            current: first,
            remaining: steps,
            applied: ControlAppliedFields::default(),
            persisted: ControlPersistedFields::default(),
            superseded_errors,
            local_only_mode,
            local_only_flag,
        },
    );
}

/// Outcome returned by [`settle_online_control_batch`] so callers can apply any trailing
/// local-only mode/flag updates without borrowing local state across two closures.
#[derive(Debug, Clone)]
pub struct OnlineControlBatchOutcome {
    pub settled_ok: bool,
    pub completed_local_only: Option<(Option<SessionMode>, bool)>,
}

/// Settles an online `PendingControlBatch` response with strict `R38-02` / `R38-03` / `R38-04` /
/// `R39-01` / `R39-02` / `R39-04` invariants:
/// - Never consumes/deletes `shim_rpc_bindings` or advances the shim cursor if SQLite settlement
///   fails (`R38-04`); persists the `0600` handoff record (`R39-04`), latches
///   `FailedControlSettlement`, and emits `ControlSettlementFailed`.
/// - Applies local provider state ONLY when `outcome.applied_to_agent` is true (`R38-02`), while
///   always marking `batch.persisted` when SQLite settled the item so `manager.rs` never clobbers
///   a newer applied setting.
/// - Atomically checks `R39-01` same-field supersession and claims the next step `'dispatched'`
///   BEFORE writing to `shim.stdin` with deterministic `control_write_id` (`R39-02`), cancelling
///   superseded items without writing them while continuing non-superseded later fields.
#[allow(clippy::too_many_arguments)]
pub async fn settle_online_control_batch<E, FApply>(
    provider_label: &str,
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    rpc_registry: &mut SessionRpcRegistry,
    pending_control_batches: &mut HashMap<String, PendingControlBatch<E>>,
    failed_control_settlements: &mut Vec<FailedControlSettlement>,
    pending_frame_boundary: &mut Option<u64>,
    mut batch: PendingControlBatch<E>,
    response_error: Option<String>,
    emit_rejection_notice: bool,
    mut apply_effect: FApply,
) -> OnlineControlBatchOutcome
where
    FApply: FnMut(E, bool, &mut ControlAppliedFields) -> Option<SessionMode>,
{
    let key = batch.current.rpc_key.clone();
    let frame_seq = *pending_frame_boundary;
    let cached_meta = rpc_registry
        .control_item_meta(&key)
        .cloned()
        .unwrap_or_default();
    if let Some(err_msg) = response_error {
        match rpc_registry
            .settle_control_op_item(&key, "rejected", &err_msg, frame_seq)
            .await
        {
            Err(settle_err) => {
                *pending_frame_boundary = None;
                let handoff = ControlSettlementHandoff {
                    op_id: batch.op_id.clone(),
                    sub_index: batch.current.sub_index,
                    rpc_key: key.clone(),
                    frame_seq: frame_seq.unwrap_or(0),
                    target_field: batch.current.target_field.clone(),
                    target_value: cached_meta.target_value.clone(),
                    status: "rejected".into(),
                    error_message: err_msg.clone(),
                };
                rpc_registry
                    .persist_control_settlement_handoff(handoff)
                    .await;
                let is_first = record_failed_control_settlement(
                    failed_control_settlements,
                    FailedControlSettlement {
                        op_id: batch.op_id.clone(),
                        sub_index: batch.current.sub_index,
                        rpc_key: key.clone(),
                        target_field: batch.current.target_field.clone(),
                        target_value: cached_meta.target_value,
                        status: "rejected".into(),
                        error_message: err_msg.clone(),
                        frame_seq,
                    },
                );
                if is_first {
                    let _ = evt_tx
                        .send(DriverEvent::ControlSettlementFailed {
                            op_id: batch.op_id.clone(),
                            rpc_key: key,
                            frame_seq: frame_seq.unwrap_or(0),
                            error: settle_err.clone(),
                        })
                        .await;
                }
                let combined_err =
                    format!("{err_msg} (additionally failed to persist rejection: {settle_err})");
                if batch.applied.is_empty() && !batch.persisted.any() {
                    batch.ack.send(ControlCommandOutcome::Rejected {
                        error: combined_err,
                    });
                } else {
                    batch.ack.send(ControlCommandOutcome::PartialDelivery {
                        error: combined_err,
                        applied: batch.applied,
                        persisted: batch.persisted,
                        transport_failure: false,
                    });
                }
                return OnlineControlBatchOutcome {
                    settled_ok: false,
                    completed_local_only: None,
                };
            }
            Ok(outcome_opt) => {
                if let Ok(true) = shim
                    .ack_control_responses_confirmed(
                        std::slice::from_ref(&key),
                        std::time::Duration::from_secs(1),
                    )
                    .await
                {
                    rpc_registry
                        .mark_control_responses_reclaimed(std::slice::from_ref(&key))
                        .await;
                }
                if outcome_opt.is_some() {
                    rpc_registry.remove_control_rpc_local(&key);
                    for rem in batch.remaining {
                        rpc_registry.remove_control_rpc_local(&rem.rpc_key);
                    }
                } else {
                    let _ = rpc_registry.consume_control_rpc(&key, frame_seq).await;
                    for rem in batch.remaining {
                        rpc_registry.rollback_control_rpc(&rem.rpc_key).await;
                    }
                }
                if emit_rejection_notice {
                    let _ = evt_tx
                        .send(DriverEvent::Notice {
                            level: "warning".into(),
                            message: format!("{provider_label} control RPC rejected: {err_msg}"),
                        })
                        .await;
                }
                if batch.applied.is_empty() && !batch.persisted.any() {
                    batch
                        .ack
                        .send(ControlCommandOutcome::Rejected { error: err_msg });
                } else {
                    batch.ack.send(ControlCommandOutcome::PartialDelivery {
                        error: err_msg,
                        applied: batch.applied,
                        persisted: batch.persisted,
                        transport_failure: false,
                    });
                }
                return OnlineControlBatchOutcome {
                    settled_ok: true,
                    completed_local_only: None,
                };
            }
        }
    }

    match rpc_registry
        .settle_control_op_item(&key, "applied", "", frame_seq)
        .await
    {
        Err(settle_err) => {
            *pending_frame_boundary = None;
            let handoff = ControlSettlementHandoff {
                op_id: batch.op_id.clone(),
                sub_index: batch.current.sub_index,
                rpc_key: key.clone(),
                frame_seq: frame_seq.unwrap_or(0),
                target_field: batch.current.target_field.clone(),
                target_value: cached_meta.target_value.clone(),
                status: "applied".into(),
                error_message: String::new(),
            };
            rpc_registry
                .persist_control_settlement_handoff(handoff)
                .await;
            let is_first = record_failed_control_settlement(
                failed_control_settlements,
                FailedControlSettlement {
                    op_id: batch.op_id.clone(),
                    sub_index: batch.current.sub_index,
                    rpc_key: key.clone(),
                    target_field: batch.current.target_field.clone(),
                    target_value: cached_meta.target_value,
                    status: "applied".into(),
                    error_message: String::new(),
                    frame_seq,
                },
            );
            if is_first {
                let _ = evt_tx
                    .send(DriverEvent::ControlSettlementFailed {
                        op_id: batch.op_id.clone(),
                        rpc_key: key,
                        frame_seq: frame_seq.unwrap_or(0),
                        error: settle_err.clone(),
                    })
                    .await;
            }
            let err_out = format!(
                "failed to persist control settlement for {}: {settle_err}",
                batch.current.method
            );
            if batch.applied.is_empty() && !batch.persisted.any() {
                batch
                    .ack
                    .send(ControlCommandOutcome::Rejected { error: err_out });
            } else {
                batch.ack.send(ControlCommandOutcome::PartialDelivery {
                    error: err_out,
                    applied: batch.applied,
                    persisted: batch.persisted,
                    transport_failure: false,
                });
            }
            OnlineControlBatchOutcome {
                settled_ok: false,
                completed_local_only: None,
            }
        }
        Ok(outcome_opt) => {
            if let Ok(true) = shim
                .ack_control_responses_confirmed(
                    std::slice::from_ref(&key),
                    std::time::Duration::from_secs(1),
                )
                .await
            {
                rpc_registry
                    .mark_control_responses_reclaimed(std::slice::from_ref(&key))
                    .await;
            }
            let applied_to_agent = outcome_opt.as_ref().is_none_or(|o| o.applied_to_agent);
            if outcome_opt.is_some() {
                rpc_registry.remove_control_rpc_local(&key);
                batch.persisted.mark_field(&batch.current.target_field);
            } else {
                let _ = rpc_registry.consume_control_rpc(&key, frame_seq).await;
            }
            let applied_mode =
                apply_effect(batch.current.effect, applied_to_agent, &mut batch.applied);
            let _ = evt_tx
                .send(DriverEvent::ControlOperationSettled {
                    op_id: batch.op_id.clone(),
                    applied_mode,
                })
                .await;
            while let Some(next_step) = batch.remaining.pop_front() {
                match rpc_registry
                    .claim_control_op_item_for_dispatch(&batch.op_id, next_step.sub_index, false)
                    .await
                {
                    Ok(ControlOpDispatchClaim::Claimed) => {
                        let cwid = control_write_idempotency_key(
                            rpc_registry.shim_instance_id(),
                            &batch.op_id,
                            next_step.sub_index,
                            &next_step.rpc_key,
                        );
                        if let Err(err) = write_control_to_shim_idempotent(
                            shim,
                            &cwid,
                            &next_step.rpc_key,
                            next_step.req_line.clone(),
                        )
                        .await
                        {
                            let msg = format!(
                                "failed to send {} to shim stdin: {err} (op_id={})",
                                next_step.method, batch.op_id
                            );
                            if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                                let _ = rpc_registry
                                    .settle_control_op_item(
                                        &next_step.rpc_key,
                                        "write_failed",
                                        &msg,
                                        None,
                                    )
                                    .await;
                                rpc_registry.rollback_control_rpc(&next_step.rpc_key).await;
                                for rem in batch.remaining {
                                    rpc_registry.remove_control_rpc_local(&rem.rpc_key);
                                }
                            }
                            let _ = evt_tx
                                .send(DriverEvent::Notice {
                                    level: "warning".into(),
                                    message: format!(
                                        "Failed to send {provider_label} {}: {msg}",
                                        next_step.method
                                    ),
                                })
                                .await;
                            if batch.applied.is_empty() && !batch.persisted.any() {
                                batch
                                    .ack
                                    .send(ControlCommandOutcome::Rejected { error: msg });
                            } else {
                                batch.ack.send(ControlCommandOutcome::PartialDelivery {
                                    error: msg,
                                    applied: batch.applied,
                                    persisted: batch.persisted,
                                    transport_failure: true,
                                });
                            }
                        } else {
                            let next_key = next_step.rpc_key.clone();
                            batch.current = next_step;
                            pending_control_batches.insert(next_key, batch);
                        }
                        return OnlineControlBatchOutcome {
                            settled_ok: true,
                            completed_local_only: None,
                        };
                    }
                    Ok(ControlOpDispatchClaim::Superseded { reason, .. }) => {
                        rpc_registry.remove_control_rpc_local(&next_step.rpc_key);
                        batch.superseded_errors.push(reason);
                        continue;
                    }
                    Ok(ControlOpDispatchClaim::NotClaimable) => {
                        let msg = format!(
                            "{provider_label} control op {} step {} was not in reserved state",
                            batch.op_id, next_step.sub_index
                        );
                        rpc_registry.remove_control_rpc_local(&next_step.rpc_key);
                        for rem in batch.remaining {
                            rpc_registry.remove_control_rpc_local(&rem.rpc_key);
                        }
                        if batch.applied.is_empty() && !batch.persisted.any() {
                            batch
                                .ack
                                .send(ControlCommandOutcome::Rejected { error: msg });
                        } else {
                            batch.ack.send(ControlCommandOutcome::PartialDelivery {
                                error: msg,
                                applied: batch.applied,
                                persisted: batch.persisted,
                                transport_failure: false,
                            });
                        }
                        return OnlineControlBatchOutcome {
                            settled_ok: true,
                            completed_local_only: None,
                        };
                    }
                    Err(err) => {
                        let msg = format!("failed to mark {} dispatched: {err}", next_step.method);
                        let _ = rpc_registry
                            .settle_control_op_item(&next_step.rpc_key, "write_failed", &msg, None)
                            .await;
                        rpc_registry.remove_control_rpc_local(&next_step.rpc_key);
                        for rem in batch.remaining {
                            rpc_registry.remove_control_rpc_local(&rem.rpc_key);
                        }
                        let _ = evt_tx
                            .send(DriverEvent::Notice {
                                level: "warning".into(),
                                message: format!(
                                    "Failed to dispatch {provider_label} {}: {msg}",
                                    next_step.method
                                ),
                            })
                            .await;
                        if batch.applied.is_empty() && !batch.persisted.any() {
                            batch
                                .ack
                                .send(ControlCommandOutcome::Rejected { error: msg });
                        } else {
                            batch.ack.send(ControlCommandOutcome::PartialDelivery {
                                error: msg,
                                applied: batch.applied,
                                persisted: batch.persisted,
                                transport_failure: false,
                            });
                        }
                        return OnlineControlBatchOutcome {
                            settled_ok: true,
                            completed_local_only: None,
                        };
                    }
                }
            }
            if batch.superseded_errors.is_empty() {
                let local_only = (batch.local_only_mode, batch.local_only_flag);
                batch.ack.send(ControlCommandOutcome::Applied {
                    persisted: batch.persisted,
                });
                OnlineControlBatchOutcome {
                    settled_ok: true,
                    completed_local_only: Some(local_only),
                }
            } else {
                let msg = batch.superseded_errors.join("; ");
                if batch.applied.is_empty() && !batch.persisted.any() {
                    batch
                        .ack
                        .send(ControlCommandOutcome::Rejected { error: msg });
                } else {
                    batch.ack.send(ControlCommandOutcome::PartialDelivery {
                        error: msg,
                        applied: batch.applied,
                        persisted: batch.persisted,
                        transport_failure: false,
                    });
                }
                OnlineControlBatchOutcome {
                    settled_ok: true,
                    completed_local_only: None,
                }
            }
        }
    }
}

/// Settles a detached / cold-reattached / post-timeout control RPC response (`R37-02` / `R38-02` /
/// `R38-03` / `R38-04` / `R39-01` / `R39-04`).
#[allow(clippy::too_many_arguments)]
pub async fn settle_detached_control_rpc<FApplyField>(
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    rpc_registry: &mut SessionRpcRegistry,
    failed_control_settlements: &mut Vec<FailedControlSettlement>,
    pending_frame_boundary: &mut Option<u64>,
    can_resume_now: bool,
    key: &str,
    response_error: Option<String>,
    mut apply_field: FApplyField,
) -> bool
where
    FApplyField: FnMut(&str, &str) -> Option<SessionMode>,
{
    let frame_seq = *pending_frame_boundary;
    let (status, err_msg) = match response_error {
        Some(e) => ("rejected", e),
        None => ("applied", String::new()),
    };
    let cached_meta = rpc_registry
        .control_item_meta(key)
        .cloned()
        .unwrap_or_default();
    match rpc_registry
        .settle_control_op_item(key, status, &err_msg, frame_seq)
        .await
    {
        Err(settle_err) => {
            *pending_frame_boundary = None;
            let handoff = ControlSettlementHandoff {
                op_id: cached_meta.op_id.clone(),
                sub_index: cached_meta.sub_index,
                rpc_key: key.to_string(),
                frame_seq: frame_seq.unwrap_or(0),
                target_field: cached_meta.target_field.clone(),
                target_value: cached_meta.target_value.clone(),
                status: status.to_string(),
                error_message: err_msg.clone(),
            };
            rpc_registry
                .persist_control_settlement_handoff(handoff)
                .await;
            let is_first = record_failed_control_settlement(
                failed_control_settlements,
                FailedControlSettlement {
                    op_id: cached_meta.op_id.clone(),
                    sub_index: cached_meta.sub_index,
                    rpc_key: key.to_string(),
                    target_field: cached_meta.target_field,
                    target_value: cached_meta.target_value,
                    status: status.to_string(),
                    error_message: err_msg,
                    frame_seq,
                },
            );
            if is_first {
                let _ = evt_tx
                    .send(DriverEvent::ControlSettlementFailed {
                        op_id: cached_meta.op_id,
                        rpc_key: key.to_string(),
                        frame_seq: frame_seq.unwrap_or(0),
                        error: settle_err,
                    })
                    .await;
            }
            false
        }
        Ok(Some(outcome)) => {
            let keys = [key.to_string()];
            if let Ok(true) = shim
                .ack_control_responses_confirmed(&keys, std::time::Duration::from_secs(1))
                .await
            {
                rpc_registry.mark_control_responses_reclaimed(&keys).await;
            }
            rpc_registry.remove_control_rpc_local(key);
            if status == "applied" {
                let applied_mode = if outcome.applied_to_agent {
                    apply_field(&outcome.item.target_field, &outcome.item.target_value)
                } else {
                    None
                };
                let _ = evt_tx
                    .send(DriverEvent::ControlOperationSettled {
                        op_id: outcome.item.op_id.clone(),
                        applied_mode,
                    })
                    .await;
                if can_resume_now && let Some(ref next_item) = outcome.next_reserved_item {
                    rpc_registry
                        .resume_persisted_control_op_item(shim, evt_tx, next_item, false, frame_seq)
                        .await;
                }
            }
            true
        }
        Ok(None) => {
            let keys = [key.to_string()];
            if let Ok(true) = shim
                .ack_control_responses_confirmed(&keys, std::time::Duration::from_secs(1))
                .await
            {
                rpc_registry.mark_control_responses_reclaimed(&keys).await;
            }
            let _ = rpc_registry.consume_control_rpc(key, frame_seq).await;
            true
        }
    }
}

/// Retries failed SQLite control settlements in-process once transient faults clear (`R38-04` /
/// `R39-04`), reclaiming the `0600` handoff log on commit.
#[allow(clippy::too_many_arguments)]
pub async fn retry_failed_control_settlements<FApplyField>(
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    rpc_registry: &mut SessionRpcRegistry,
    failed_control_settlements: &mut Vec<FailedControlSettlement>,
    shim_seq_tracker: &AtomicU64,
    last_seen_frame_seq: u64,
    oldest_pending_attribution_seq: Option<u64>,
    can_resume_now: bool,
    mut apply_field: FApplyField,
) where
    FApplyField: FnMut(&str, &str) -> Option<SessionMode>,
{
    if failed_control_settlements.is_empty() {
        return;
    }
    let pending = std::mem::take(failed_control_settlements);
    let mut still_failed = Vec::new();
    let mut cleared_any = false;
    for entry in pending {
        match rpc_registry
            .settle_control_op_item(
                &entry.rpc_key,
                &entry.status,
                &entry.error_message,
                entry.frame_seq,
            )
            .await
        {
            Err(_) => {
                still_failed.push(entry);
            }
            Ok(outcome_opt) => {
                cleared_any = true;
                if let Ok(true) = shim
                    .ack_control_responses_confirmed(
                        std::slice::from_ref(&entry.rpc_key),
                        std::time::Duration::from_secs(1),
                    )
                    .await
                {
                    rpc_registry
                        .mark_control_responses_reclaimed(std::slice::from_ref(&entry.rpc_key))
                        .await;
                }
                if outcome_opt.is_some() {
                    rpc_registry.remove_control_rpc_local(&entry.rpc_key);
                } else {
                    let _ = rpc_registry
                        .consume_control_rpc(&entry.rpc_key, entry.frame_seq)
                        .await;
                }
                let _ = evt_tx
                    .send(DriverEvent::ControlSettlementCleared {
                        frame_seq: entry.frame_seq.unwrap_or(0),
                    })
                    .await;
                if let Some(outcome) = outcome_opt
                    && entry.status == "applied"
                {
                    let applied_mode = if outcome.applied_to_agent {
                        apply_field(&outcome.item.target_field, &outcome.item.target_value)
                    } else {
                        None
                    };
                    let _ = evt_tx
                        .send(DriverEvent::ControlOperationSettled {
                            op_id: outcome.item.op_id.clone(),
                            applied_mode,
                        })
                        .await;
                    if can_resume_now && let Some(ref next_item) = outcome.next_reserved_item {
                        rpc_registry
                            .resume_persisted_control_op_item(
                                shim,
                                evt_tx,
                                next_item,
                                false,
                                entry.frame_seq,
                            )
                            .await;
                    }
                }
            }
        }
    }
    *failed_control_settlements = still_failed;
    if cleared_any {
        let _ = rpc_registry.replay_control_settlement_handoff().await;
    }
    if cleared_any
        && failed_control_settlements.is_empty()
        && last_seen_frame_seq > 0
        && oldest_pending_attribution_seq.is_none_or(|min_seq| last_seen_frame_seq < min_seq)
    {
        shim_seq_tracker.fetch_max(last_seen_frame_seq, std::sync::atomic::Ordering::Relaxed);
        emit_shim_frame_boundary(evt_tx, last_seen_frame_seq).await;
    }
}

/// Outcome returned by [`reconcile_reattach_control_ops`] (`R40-02`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ControlReconcileOutcome {
    /// All pending reattach control ops were authoritatively reconciled (or the connection closed).
    Complete,
    /// At least one in-flight control op could not be authoritatively verified due to a transient
    /// query timeout or ledger read error. Callers MUST NOT mark reattach reconciliation complete
    /// and MUST schedule a non-blocking bounded backoff retry on the SAME live shim connection.
    NeedsRetry,
}

/// Bounded non-blocking exponential backoff (`250ms -> 500ms -> 1s -> 2s` cap) for live-connection
/// reattach control reconciliation (`R40-02`).
#[derive(Debug, Clone)]
pub struct ReattachControlReconcileState {
    pub completed: bool,
    pub next_retry_at: Option<tokio::time::Instant>,
    pub backoff_ms: u64,
}

impl ReattachControlReconcileState {
    pub fn new(is_reattached: bool) -> Self {
        Self {
            completed: !is_reattached,
            next_retry_at: None,
            backoff_ms: 250,
        }
    }

    pub fn is_due(&self) -> bool {
        !self.completed
            && self
                .next_retry_at
                .is_none_or(|deadline| tokio::time::Instant::now() >= deadline)
    }

    pub fn retry_deadline(&self) -> Option<tokio::time::Instant> {
        if self.completed {
            None
        } else {
            self.next_retry_at
        }
    }

    pub fn record_outcome(&mut self, outcome: ControlReconcileOutcome) {
        match outcome {
            ControlReconcileOutcome::Complete => {
                self.completed = true;
                self.next_retry_at = None;
                self.backoff_ms = 250;
            }
            ControlReconcileOutcome::NeedsRetry => {
                self.completed = false;
                let delay = self.backoff_ms;
                self.next_retry_at =
                    Some(tokio::time::Instant::now() + std::time::Duration::from_millis(delay));
                self.backoff_ms = (self.backoff_ms.saturating_mul(2)).min(2_000);
            }
        }
    }
}

/// Post-replay cold-reattach control reconciliation (`R38-03` / `R39-01` / `R39-02` / `R39-04` /
/// `R40-01` / `R40-02` / `R40-03` / `R41-01` / `R41-02` / `R41-04`):
/// 1. Replays any DB-bound `0600` control settlement handoff records first.
/// 2. Cascades `'cancelled'` onto orphaned `'reserved'` items behind non-superseded failures.
/// 3. ALWAYS queries `orbit-shim`'s persistent `0600` control-response ledger (`&[]`, all unacked
///    entries) when `supports_control_tracking()` — settling any ring-evicted responses for active
///    `'dispatched'` items AND re-acknowledging/reclaiming any responses whose SQLite operation
///    already reached a terminal `'applied'` / `'rejected'` state (`R41-04`, retrying on timeout or
///    ledger error until `AckControlResponsesAck` confirms cleanup).
/// 4. For remaining `'dispatched'` items without a recorded response, queries `QueryWriteStatus`
///    (with integrity-verified `0600` disk-ledger fallback beyond 65,536 entries, `R41-01`):
///    - **`NotDelivered`**: the ONLY status that authorizes crash-before-write resend (via `R39-01`
///      supersession claim).
///    - **`Failed { error }`**: NEVER resends (`0` outbound `WriteStdin`); settles immediately in
///      SQLite to `'write_failed'` (cascading `'cancelled'` onto subsequent `'reserved'` steps).
///    - **`InFlight`**: does NOT resend and does NOT finish reconciliation — returns `NeedsRetry`
///      so bounded backoff keeps polling on the SAME live connection until `Delivered` or `Failed`!
///    - **`Delivered`**: does NOT resend; waits cleanly for the peer response.
///    - **`Unknown` / timeout**: fail-closed — NEVER resends; returns `NeedsRetry`.
/// 5. Resumes the earliest `'reserved'` step of any combined op with no active `'dispatched'` step.
#[allow(clippy::too_many_arguments)]
pub async fn reconcile_reattach_control_ops<FApplyField>(
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    rpc_registry: &mut SessionRpcRegistry,
    failed_control_settlements: &mut Vec<FailedControlSettlement>,
    frame_seq: Option<u64>,
    mut apply_field: FApplyField,
) -> ControlReconcileOutcome
where
    FApplyField: FnMut(&str, &str) -> Option<SessionMode>,
{
    let _ = rpc_registry.replay_control_settlement_handoff().await;
    match rpc_registry.reconcile_and_list_pending_control_ops().await {
        Ok((dispatched_items, resumable_items)) => {
            let mut needs_retry = false;
            for item in &dispatched_items {
                if !item.rpc_key.is_empty() {
                    rpc_registry.control_rpcs.insert(item.rpc_key.clone());
                    if !item.target_field.is_empty() {
                        rpc_registry
                            .control_target_fields
                            .insert(item.rpc_key.clone(), item.target_field.clone());
                    }
                    rpc_registry.control_item_meta.insert(
                        item.rpc_key.clone(),
                        ControlItemMeta {
                            op_id: item.op_id.clone(),
                            sub_index: item.sub_index,
                            target_field: item.target_field.clone(),
                            target_value: item.target_value.clone(),
                        },
                    );
                }
            }
            let mut settled_rpc_keys: std::collections::HashSet<String> =
                std::collections::HashSet::new();
            let active_dispatched: Vec<PersistedControlOpItem> = dispatched_items
                .into_iter()
                .filter(|item| {
                    !failed_control_settlements
                        .iter()
                        .any(|f| f.rpc_key == item.rpc_key)
                })
                .collect();
            if shim.supports_control_tracking() {
                // Step A (`R40-03` / `R41-04`): ALWAYS query ALL unacked responses on the live
                // shim (even when `active_dispatched` is empty!) so both ring-evicted pending
                // replies AND previously-dropped `AckControlResponses` are settled / reclaimed!
                let active_by_rpc: HashMap<&str, &PersistedControlOpItem> = active_dispatched
                    .iter()
                    .filter(|item| !item.rpc_key.is_empty())
                    .map(|item| (item.rpc_key.as_str(), item))
                    .collect();
                let live_shim_inst = shim.shim_instance_id().unwrap_or("").trim();
                let unreclaimed_keys = rpc_registry
                    .list_unreclaimed_settled_control_rpc_keys()
                    .await;
                let all_settled_keys = rpc_registry.list_settled_control_rpc_keys().await;
                let mut keys_to_reclaim: Vec<String> = Vec::new();
                let mut seen_reclaim: std::collections::HashSet<String> =
                    std::collections::HashSet::new();
                for k in unreclaimed_keys {
                    if !failed_control_settlements.iter().any(|f| f.rpc_key == k)
                        && seen_reclaim.insert(k.clone())
                    {
                        keys_to_reclaim.push(k);
                    }
                }
                match shim
                    .query_control_responses_in_band(&[], std::time::Duration::from_secs(1))
                    .await
                {
                    Err(orbit_shim::ShimError::ChannelClosed) => {
                        return ControlReconcileOutcome::Complete;
                    }
                    Ok(res) if res.supported => {
                        if res.ledger_error {
                            needs_retry = true;
                        }
                        for rec in res.responses {
                            if let Some((rk, resp_err)) =
                                extract_control_rpc_response_from_stdout_line(
                                    &rec.raw_response_json,
                                )
                            {
                                if let Some(item) = active_by_rpc.get(rk.as_str()) {
                                    // R44-02: Verify complete physical-instance + `(op_id, sub_index, rpc_key)`
                                    // binding on live-reattach responses BEFORE settling SQLite!
                                    let binding_ok =
                                        (!live_shim_inst.is_empty()
                                            && rec.shim_instance_id.trim() == live_shim_inst)
                                            && orbit_shim::parse_control_write_id(
                                                &rec.control_write_id,
                                            )
                                            .is_some_and(|(c_inst, c_op, c_sub, c_rk)| {
                                                c_inst == live_shim_inst
                                                    && c_op == item.op_id
                                                    && c_sub == item.sub_index
                                                    && c_rk == rk
                                            });
                                    if !binding_ok {
                                        needs_retry = true;
                                        continue;
                                    }
                                    let mut resp_boundary = Some(rec.frame_seq);
                                    let _ = settle_detached_control_rpc(
                                        shim,
                                        evt_tx,
                                        rpc_registry,
                                        failed_control_settlements,
                                        &mut resp_boundary,
                                        true,
                                        &rk,
                                        resp_err,
                                        &mut apply_field,
                                    )
                                    .await;
                                    settled_rpc_keys.insert(rk);
                                } else if all_settled_keys.contains(&rk)
                                    && !failed_control_settlements.iter().any(|f| f.rpc_key == rk)
                                    && seen_reclaim.insert(rk.clone())
                                {
                                    keys_to_reclaim.push(rk);
                                }
                            }
                        }
                    }
                    _ => {
                        needs_retry = true;
                    }
                }
                if !keys_to_reclaim.is_empty() {
                    match shim
                        .ack_control_responses_confirmed(
                            &keys_to_reclaim,
                            std::time::Duration::from_secs(1),
                        )
                        .await
                    {
                        Err(orbit_shim::ShimError::ChannelClosed) => {
                            return ControlReconcileOutcome::Complete;
                        }
                        Ok(true) => {
                            rpc_registry
                                .mark_control_responses_reclaimed(&keys_to_reclaim)
                                .await;
                        }
                        Ok(false) => {
                            needs_retry = true;
                        }
                        Err(_) => {
                            needs_retry = true;
                        }
                    }
                }
                // Step B (`R40-01` / `R40-02` / `R41-01` / `R41-02`): Exact 5-state reconciliation
                // against authoritative `QueryWriteStatus` (NEVER short-circuiting on stale
                // `AttachAck` snapshots):
                //   - `NotDelivered`: ONLY authorized resend condition.
                //   - `Failed { error }`: ZERO outbound `WriteStdin`; settle `write_failed` now!
                //   - `InFlight`: keep polling via `NeedsRetry` until `Delivered` or `Failed`!
                //   - `Delivered`: wait cleanly for peer reply without resending.
                //   - `Unknown` / timeout: fail-closed, `NeedsRetry`.
                let remaining_dispatched: Vec<PersistedControlOpItem> = active_dispatched
                    .into_iter()
                    .filter(|item| !settled_rpc_keys.contains(&item.rpc_key))
                    .collect();
                if !remaining_dispatched.is_empty() {
                    let inst_id = rpc_registry.shim_instance_id().to_string();
                    let query_keys: Vec<String> = remaining_dispatched
                        .iter()
                        .map(|item| {
                            control_write_idempotency_key(
                                &inst_id,
                                &item.op_id,
                                item.sub_index,
                                &item.rpc_key,
                            )
                        })
                        .collect();
                    match shim
                        .query_write_status_in_band(&query_keys, std::time::Duration::from_secs(1))
                        .await
                    {
                        Err(orbit_shim::ShimError::ChannelClosed) => {
                            return ControlReconcileOutcome::Complete;
                        }
                        Ok(res) if res.supported => {
                            let live_status_map: HashMap<String, orbit_shim::ShimWriteStatus> = res
                                .entries
                                .into_iter()
                                .map(|e| (e.idempotency_key, e.status))
                                .collect();
                            for item in remaining_dispatched {
                                let cwid = control_write_idempotency_key(
                                    &inst_id,
                                    &item.op_id,
                                    item.sub_index,
                                    &item.rpc_key,
                                );
                                match live_status_map.get(&cwid) {
                                    Some(orbit_shim::ShimWriteStatus::NotDelivered) => {
                                        rpc_registry
                                            .resume_persisted_control_op_item(
                                                shim, evt_tx, &item, true, frame_seq,
                                            )
                                            .await;
                                    }
                                    Some(orbit_shim::ShimWriteStatus::Failed { error }) => {
                                        let err_msg = if error.trim().is_empty() {
                                            "shim confirmed child stdin write failed".to_string()
                                        } else {
                                            format!(
                                                "failed to send {} to shim stdin: {error}",
                                                item.method
                                            )
                                        };
                                        match rpc_registry
                                            .settle_control_op_item(
                                                &item.rpc_key,
                                                "write_failed",
                                                &err_msg,
                                                frame_seq,
                                            )
                                            .await
                                        {
                                            Ok(_) => {
                                                rpc_registry
                                                    .remove_control_rpc_local(&item.rpc_key);
                                                let _ = evt_tx
                                                    .send(DriverEvent::ControlOperationSettled {
                                                        op_id: item.op_id.clone(),
                                                        applied_mode: None,
                                                    })
                                                    .await;
                                            }
                                            Err(_) => {
                                                needs_retry = true;
                                            }
                                        }
                                    }
                                    Some(orbit_shim::ShimWriteStatus::InFlight { .. }) => {
                                        needs_retry = true;
                                    }
                                    Some(orbit_shim::ShimWriteStatus::Delivered { .. }) => {}
                                    Some(orbit_shim::ShimWriteStatus::Unknown) | None => {
                                        needs_retry = true;
                                    }
                                }
                            }
                        }
                        _ => {
                            needs_retry = true;
                        }
                    }
                }
            }
            for item in resumable_items {
                rpc_registry
                    .resume_persisted_control_op_item(shim, evt_tx, &item, false, frame_seq)
                    .await;
            }
            if needs_retry {
                ControlReconcileOutcome::NeedsRetry
            } else {
                ControlReconcileOutcome::Complete
            }
        }
        Err(err) => {
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "warning".into(),
                    message: format!("Failed to reconcile persisted control operations: {err}"),
                })
                .await;
            ControlReconcileOutcome::NeedsRetry
        }
    }
}

/// Converges all online and persisted pending control operations when a shim exits (`R38-03` /
/// `R39-03` / `R39-04`): ensures every unsettled peer-confirmed receipt in
/// `failed_control_settlements` is durably persisted in the `0600` handoff log BEFORE exit and
/// excludes those `rpc_key`s from `'write_failed'` termination.
pub async fn fail_control_ops_on_exit<E>(
    code: Option<i32>,
    rpc_registry: &mut SessionRpcRegistry,
    pending_control_batches: &mut HashMap<String, PendingControlBatch<E>>,
    failed_control_settlements: &[FailedControlSettlement],
    frame_seq: Option<u64>,
) {
    for entry in failed_control_settlements {
        rpc_registry
            .persist_control_settlement_handoff(ControlSettlementHandoff {
                op_id: entry.op_id.clone(),
                sub_index: entry.sub_index,
                rpc_key: entry.rpc_key.clone(),
                frame_seq: entry.frame_seq.unwrap_or(0),
                target_field: entry.target_field.clone(),
                target_value: entry.target_value.clone(),
                status: entry.status.clone(),
                error_message: entry.error_message.clone(),
            })
            .await;
    }
    let excluded_keys: Vec<String> = failed_control_settlements
        .iter()
        .map(|f| f.rpc_key.clone())
        .collect();
    for (_, batch) in pending_control_batches.drain() {
        let err_msg = format!(
            "driver exited before acknowledging {} (exit_code={code:?})",
            batch.current.method
        );
        if !excluded_keys.contains(&batch.current.rpc_key) {
            let _ = rpc_registry
                .settle_control_op_item(&batch.current.rpc_key, "write_failed", &err_msg, frame_seq)
                .await;
        }
        rpc_registry.remove_control_rpc_local(&batch.current.rpc_key);
        for rem in batch.remaining {
            rpc_registry.remove_control_rpc_local(&rem.rpc_key);
        }
        if batch.applied.is_empty() && !batch.persisted.any() {
            batch
                .ack
                .send(ControlCommandOutcome::Rejected { error: err_msg });
        } else {
            batch.ack.send(ControlCommandOutcome::PartialDelivery {
                error: err_msg,
                applied: batch.applied,
                persisted: batch.persisted,
                transport_failure: true,
            });
        }
    }
    let exit_msg = format!(
        "driver exited before acknowledging pending control operation (exit_code={code:?})"
    );
    let _ = rpc_registry
        .fail_pending_control_ops_on_exit_excluding(&excluded_keys, &exit_msg, frame_seq)
        .await;
}

/// Maps a failed [`write_prompt_to_shim`] error onto a [`PromptDeliveryReceipt`], strictly
/// distinguishing confirmed-unsent pipe failures (`BrokenPipe` / `ConfirmedWriteFailed` /
/// `ChannelClosed` / `WriteAckUnsupported`) from uncertain `InFlight` timeouts (`WriteAckTimedOut`)
/// (R22-01 / R22-03).
pub fn reject_prompt_receipt_for_shim_err(
    receipt: &PromptDeliveryReceipt,
    err: &orbit_shim::ShimError,
) {
    if matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
        receipt.reject_uncertain(err.to_string());
    } else {
        receipt.reject_confirmed_unsent(err.to_string());
    }
}

/// Holds persisted open (`streaming == true`) assistant segments whose `covered_through_shim_seq`
/// is strictly greater than the cold-reattach `boot_seq` (`confirmed_cursor`) (R22-02).
///
/// Keeping post-cursor open segments deferred until replay actually reaches their segment prevents
/// an earlier missing tool/thought frame (e.g. frame 4 tool_call before frame 5 `_2`) from
/// prematurely closing `_2` and allocating a duplicate `_3`.
#[derive(Debug, Default, Clone)]
pub struct DeferredOpenSegments {
    by_item_id: HashMap<String, String>,
}

impl DeferredOpenSegments {
    pub fn insert(&mut self, item_id: String, text: String) {
        if !item_id.is_empty() {
            self.by_item_id.insert(item_id, text);
        }
    }

    pub fn take(&mut self, item_id: &str) -> Option<String> {
        self.by_item_id.remove(item_id)
    }

    pub fn clear(&mut self) {
        self.by_item_id.clear();
    }
}

/// Shared pure calculation of a cold-reattaching provider's initial consumed cursor (`boot_seq`)
/// and replay fence target (`replay_target_seq`) across all 6 providers (R20-01):
/// - NEVER treats `AttachAck.latest_seq` as an already-consumed cursor unless the caller
///   explicitly passed `shim_after_seq == Some(u64::MAX)` (skip-replay tail attach);
/// - Whenever `ack_latest_seq > boot_seq`, arms `replay_target_seq = ack_latest_seq` so inbound
///   `DriverCommand`s wait until buffered frames through `ack_latest_seq` actually arrive and
///   `emit_shim_frame_boundary(boot_seq)` NEVER advances SQLite's cursor past undelivered frames.
pub fn resolve_reattach_replay_bounds(
    is_reattached: bool,
    cfg_shim_after_seq: Option<u64>,
    tracker_seq: u64,
    ack_latest_seq: u64,
) -> (u64, u64) {
    if !is_reattached {
        return (tracker_seq, 0);
    }
    let boot_seq = match cfg_shim_after_seq {
        Some(u64::MAX) => ack_latest_seq,
        Some(seq) => seq,
        None => tracker_seq,
    };
    let replay_target_seq = if ack_latest_seq > boot_seq {
        ack_latest_seq
    } else {
        0
    };
    (boot_seq, replay_target_seq)
}

/// Shared pure frame-evidence deduplication guard for cold-reattached open assistant segments
/// across streaming providers (R18-04 / R19-03):
/// - Skips ONLY replayed frames with `frame_seq <= covered_through_shim_seq` whose text is
///   provably already folded into preloaded SQLite / new-format spill state;
/// - NEVER applies string-overlap, prefix/suffix, or substring-containment heuristics, so
///   legitimate repeated model deltas (e.g. repeated `"AAA-prefix"` or `"green"` on frame 4) are
///   always preserved verbatim.
#[derive(Debug, Default)]
pub struct ReattachSegmentGuard {
    provenance: HashMap<String, OpenSegmentReattachProvenance>,
}

impl ReattachSegmentGuard {
    pub fn new(provenance: &HashMap<String, OpenSegmentReattachProvenance>) -> Self {
        Self {
            provenance: provenance.clone(),
        }
    }

    pub fn clear(&mut self) {
        self.provenance.clear();
    }

    pub fn insert_provenance(&mut self, item_id: String, prov: OpenSegmentReattachProvenance) {
        self.provenance.insert(item_id, prov);
    }

    pub fn is_ambiguous_legacy(&self, item_id: &str) -> bool {
        self.provenance
            .get(item_id)
            .is_some_and(|p| p.ambiguous_ring_evicted_legacy)
    }

    /// Maps `item_id` to an isolated `{item_id}__reconcile_replay` segment when the original
    /// legacy open segment has unverifiable ring-evicted provenance (R21-05), returning
    /// `(effective_item_id, is_reconcile_isolated)`.
    pub fn resolve_replay_item_id(&self, item_id: &str) -> (String, bool) {
        if self.is_ambiguous_legacy(item_id) {
            (format!("{item_id}__reconcile_replay"), true)
        } else {
            (item_id.to_string(), false)
        }
    }

    /// Applies an incoming streaming delta `chunk` for `item_id` from `frame_seq` onto `accum`.
    /// Returns `true` when `accum` changed and should be emitted, or `false` when `frame_seq` is
    /// provably `<= covered_through_shim_seq` (already folded into preloaded state).
    pub fn apply_chunk(
        &mut self,
        item_id: &str,
        accum: &mut String,
        chunk: &str,
        frame_seq: Option<u64>,
    ) -> bool {
        if let Some(seq) = frame_seq
            && let Some(prov) = self.provenance.get(item_id)
            && prov.covered_through_shim_seq > 0
            && seq <= prov.covered_through_shim_seq
        {
            return false;
        }
        accum.push_str(chunk);
        true
    }
}

/// Attempts to reattach to a surviving stdio shim without EVER killing or replacing a process that
/// is still alive (`AliveButBusy`) (R18-01).
/// - `Ok(Some(client))` => attached to surviving shim (`is_reattached = true`);
/// - `Ok(None)` => shim is `ConfirmedDead` (or `!cfg.reattach_existing_shim`), safe to spawn fresh;
/// - `Err(msg)` => surviving shim is STILL ALIVE (`AliveButBusy`); callers MUST fail without
///   killing the shim or resetting `shim_cursor_generation`.
pub async fn try_reattach_surviving_shim(
    cfg: &SessionLaunchConfig,
) -> Result<Option<orbit_shim::ShimClient>, String> {
    if let Some(ref slot) = cfg.persisted_reattach_state.offline_replay_shim
        && let Some(client) = slot.take()
    {
        return Ok(Some(client));
    }
    if !cfg.reattach_existing_shim {
        return Ok(None);
    }
    for attempt in 0..2 {
        match orbit_shim::reattach_existing_shim_after(&cfg.shim_socket, cfg.shim_after_seq).await {
            orbit_shim::ShimReattachOutcome::Attached(client) => return Ok(Some(client)),
            orbit_shim::ShimReattachOutcome::ConfirmedDead => return Ok(None),
            orbit_shim::ShimReattachOutcome::AliveButBusy(reason) => {
                if attempt == 0 {
                    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                    continue;
                }
                return Err(format!(
                    "surviving shim is still alive but transiently busy ({reason}); preserving process and cursor generation"
                ));
            }
        }
    }
    Err("surviving shim is still alive but transiently busy".into())
}

/// Authoritative frame-boundary reattach replay router shared across all 6 provider drivers
/// (R16-01 / R17-01 / R18-03 / R19-01 / R19-04):
/// - NEVER silently drops unconfirmed shim frames `> confirmed_shim_cursor` (even if a turn or a
///   later turn was already settled in SQLite); instead routes settled historical turns with
///   `historical_recovery = true` so SQLite's frame-and-identity idempotency recovers any earlier
///   failed sibling write (`AAA-proof-of-work-finished`, `missing-sibling`) without duplicating or
///   reordering already-persisted events;
/// - Merges both `AttachAck::dispatched_prompts` and per-key `QueryDispatched` hits
///   (`extra_dispatched`) so deferred prompts aged out of the 4,096 snapshot still resume their
///   original in-flight execution without re-queueing or wedging follow-ups (R19-04);
/// - Retains the exact `dispatched_after_seq` boundary per turn and discards gap-evicted dead
///   turns whose entire output window predates `earliest_buffered_seq`.
#[derive(Debug, Default)]
pub struct ReattachReplayRouter {
    pending_turns: VecDeque<AlreadyDispatchedTurn>,
    reattach_latest_seq: u64,
    replay_target_seq: u64,
}

impl ReattachReplayRouter {
    pub fn has_pending_turns(&self) -> bool {
        !self.pending_turns.is_empty()
    }

    pub fn reattach_latest_seq(&self) -> u64 {
        self.reattach_latest_seq
    }

    /// Returns `true` while buffered shim frames up to `replay_target_seq` are still draining
    /// right after cold reattach so new inbound `DriverCommand`s wait ~ms for replay completion
    /// instead of interleaving into the middle of replayed historical turns (R19-01).
    pub fn is_replaying(&self, last_seen_frame_seq: u64) -> bool {
        self.replay_target_seq > 0 && last_seen_frame_seq < self.replay_target_seq
    }

    /// Pops an already-dispatched **unsettled** follow-up turn at idle reattach boot ONLY when its
    /// `dispatched_after_seq <= boot_seq` AND `eligible_for_boot_activation == true`, proving both
    /// that earlier turn frames were consumed before cold reattach AND that positive provenance
    /// justifies activating it as a live foreground turn (R17-01 / R19-01). Historical recovery
    /// turns activate strictly on demand in [`take_turn_for_frame`] when their frames actually
    /// arrive from the shim.
    pub fn pop_ready_at_boot(&mut self, boot_seq: u64) -> Option<QueuedDriverPrompt> {
        if self.pending_turns.front().is_some_and(|t| {
            !t.historical_recovery
                && t.eligible_for_boot_activation
                && t.dispatched_after_seq <= boot_seq
        }) {
            self.pending_turns.pop_front().map(|t| t.prompt)
        } else {
            None
        }
    }

    /// Checks whether incoming replayed frame `frame_seq` has crossed into a dispatched turn
    /// (unsettled live follow-up OR settled historical turn replaying unconfirmed frames
    /// `> confirmed_shim_cursor` for idempotent missing-event recovery), discarding any earlier
    /// gap-evicted entries and returning the exact owning turn when it differs from
    /// `current_active_turn` (R17-01 / R19-01).
    pub fn take_turn_for_frame(
        &mut self,
        frame_seq: Option<u64>,
        current_active_turn: Option<&str>,
    ) -> Option<ReattachTurnSwitch> {
        let seq = frame_seq?;
        if self.reattach_latest_seq == 0 || seq > self.reattach_latest_seq {
            return None;
        }
        let mut matched: Option<AlreadyDispatchedTurn> = None;
        while let Some(front) = self.pending_turns.front() {
            if front.dispatched_after_seq < seq {
                matched = self.pending_turns.pop_front();
            } else {
                break;
            }
        }
        let chosen = matched?;
        if current_active_turn == Some(chosen.prompt.turn_id.as_str()) {
            return None;
        }
        Some(ReattachTurnSwitch {
            prompt: chosen.prompt,
            historical_recovery: chosen.historical_recovery,
        })
    }

    /// Pops the next already-dispatched **unsettled** follow-up turn right after an active turn
    /// completes at `frame_seq`, ONLY when `frame_seq >= next.dispatched_after_seq` (or
    /// `frame_seq` is `None`) so an earlier turn's completion NEVER prematurely activates a later
    /// turn (R17-01 / R19-01).
    pub fn pop_ready_on_turn_end(&mut self, frame_seq: Option<u64>) -> Option<QueuedDriverPrompt> {
        let ready = self.pending_turns.front().is_some_and(|t| {
            !t.historical_recovery && frame_seq.is_none_or(|s| s >= t.dispatched_after_seq)
        });
        if ready {
            self.pending_turns.pop_front().map(|t| t.prompt)
        } else {
            None
        }
    }
}

/// Hydrates persisted driver-deferred prompts into a provider's internal priority queues on cold
/// reattach, reconciling against BOTH the surviving shim's `AttachAck` (`shim_dispatched`) AND
/// per-key `QueryDispatched` hits (`extra_dispatched`) plus SQLite `settled_turn_ids` and
/// `settled_within_confirmed_cursor` (R15-01 / R16-01 / R17-01 / R19-01 / R19-04):
/// - Unsettled prompts NOT yet written by the surviving shim enter the priority queues so they
///   dispatch exact-once after the active turn settles;
/// - Unsettled prompts ALREADY written to `child_stdin` by the surviving shim (whether present in
///   the 4,096 snapshot or found via `QueryDispatched`) enter `ReattachReplayRouter::pending_turns`
///   (`historical_recovery = false`) WITH their exact `dispatched_after_seq` boundary;
/// - Settled turns NOT proven finished `<= boot_seq` (`!settled_within_confirmed_cursor`) and not
///   evicted by a ring gap enter `ReattachReplayRouter::pending_turns` with
///   `historical_recovery = true` so frames `> confirmed_shim_cursor` still in the ring replay
///   under their original `turn_id` and recover any missing replies/tools idempotently (R19-01).
#[allow(clippy::too_many_arguments)]
pub fn hydrate_persisted_deferred_prompts(
    persisted: &[PersistedDeferredPrompt],
    shim_dispatched: &[orbit_shim::DispatchedPromptRecord],
    extra_dispatched: &[orbit_shim::DispatchedPromptRecord],
    settled_turn_ids: &std::collections::HashSet<String>,
    settled_within_confirmed_cursor: &std::collections::HashSet<String>,
    current_active_turn_id: Option<&str>,
    boot_seq: u64,
    earliest_buffered_seq: u64,
    reattach_latest_seq: u64,
    seen_prompt_ids: &mut PromptMessageIdDeduper,
    pending_interrupt_replacement: &mut Option<QueuedDriverPrompt>,
    pending_human_steers: &mut VecDeque<QueuedDriverPrompt>,
    pending_prompts: &mut VecDeque<QueuedDriverPrompt>,
) -> ReattachReplayRouter {
    let empty_pending_dispatches = std::collections::HashSet::new();
    hydrate_persisted_deferred_prompts_with_settlement(
        persisted,
        shim_dispatched,
        extra_dispatched,
        settled_turn_ids,
        settled_within_confirmed_cursor,
        current_active_turn_id,
        boot_seq,
        earliest_buffered_seq,
        reattach_latest_seq,
        false,
        0,
        &empty_pending_dispatches,
        seen_prompt_ids,
        pending_interrupt_replacement,
        pending_human_steers,
        pending_prompts,
    )
}

/// Settlement-aware cold-reattach hydration used by all 6 provider drivers.
///
/// Strictly decouples historical frame attribution from live foreground turn activation:
/// - Explicit `persisted` (`driver_deferred_prompts`) rows that are unsettled remain eligible for
///   boot activation (`eligible_for_boot_activation = true`) when already written to stdin.
/// - Shim-only `DispatchedPromptRecord`s (not in `driver_deferred_prompts`) that causally predate
///   `max_settled_shim_seq` OR occur on a foreground-settled agent (`persisted_status_settled_at_boot`)
///   without an active `pending_prompt_dispatches` entry NEVER boot-activate as live `Running` and
///   are pruned completely when `reattach_latest_seq <= boot_seq` (so they cannot block
///   `pending_turns.front()` or resurrect dead turns). When `reattach_latest_seq > boot_seq`,
///   pre-settlement turns enter strictly as `historical_recovery = true` for idempotent frame replay.
#[allow(clippy::too_many_arguments)]
pub fn hydrate_persisted_deferred_prompts_with_settlement(
    persisted: &[PersistedDeferredPrompt],
    shim_dispatched: &[orbit_shim::DispatchedPromptRecord],
    extra_dispatched: &[orbit_shim::DispatchedPromptRecord],
    settled_turn_ids: &std::collections::HashSet<String>,
    settled_within_confirmed_cursor: &std::collections::HashSet<String>,
    current_active_turn_id: Option<&str>,
    boot_seq: u64,
    earliest_buffered_seq: u64,
    reattach_latest_seq: u64,
    persisted_status_settled_at_boot: bool,
    max_settled_shim_seq: u64,
    active_pending_dispatch_turn_ids: &std::collections::HashSet<String>,
    seen_prompt_ids: &mut PromptMessageIdDeduper,
    pending_interrupt_replacement: &mut Option<QueuedDriverPrompt>,
    pending_human_steers: &mut VecDeque<QueuedDriverPrompt>,
    pending_prompts: &mut VecDeque<QueuedDriverPrompt>,
) -> ReattachReplayRouter {
    // R19-04: Merge `AttachAck` snapshot + exact per-key `QueryDispatched` hits (deduped by
    // `message_id`), preserving `dispatched_after_seq` chronological order.
    let mut merged_seen: std::collections::HashSet<String> = std::collections::HashSet::new();
    let mut effective_dispatched: Vec<orbit_shim::DispatchedPromptRecord> = Vec::new();
    for rec in extra_dispatched.iter().chain(shim_dispatched.iter()) {
        if merged_seen.insert(rec.message_id.clone()) {
            effective_dispatched.push(rec.clone());
        }
    }
    effective_dispatched.sort_by_key(|r| r.dispatched_after_seq);

    let mut boundaries: Vec<(u64, usize, String, bool)> = effective_dispatched
        .iter()
        .enumerate()
        .filter_map(|(idx, rec)| {
            let tid = rec
                .turn_id
                .as_deref()
                .map(str::trim)
                .filter(|t| !t.is_empty())?;
            let settled = settled_turn_ids.contains(tid);
            Some((rec.dispatched_after_seq, idx, tid.to_string(), settled))
        })
        .collect();
    boundaries.sort_by_key(|(seq, idx, _, _)| (*seq, *idx));

    let ring_has_gap =
        earliest_buffered_seq > 1 && boot_seq < earliest_buffered_seq.saturating_sub(1);

    let is_evicted_by_ring_gap = |after_seq: u64, tid: &str| -> bool {
        if !ring_has_gap {
            return false;
        }
        boundaries.iter().any(|(b_seq, _, b_tid, _)| {
            b_tid != tid && *b_seq >= after_seq && *b_seq < earliest_buffered_seq
        })
    };

    let superseded_before_or_at_boot = |after_seq: u64, tid: &str| -> bool {
        boundaries
            .iter()
            .any(|(b_seq, _, b_tid, _)| b_tid != tid && *b_seq > after_seq && *b_seq <= boot_seq)
    };

    let mut already_dispatched: Vec<(u64, usize, AlreadyDispatchedTurn)> = Vec::new();
    let mut accounted_mids: std::collections::HashSet<String> = std::collections::HashSet::new();

    for (idx, item) in persisted.iter().enumerate() {
        let _ = seen_prompt_ids.is_duplicate_and_record(Some(&item.message_id));
        if settled_turn_ids.contains(&item.turn_id) {
            continue;
        }
        if let Some(rec) = effective_dispatched
            .iter()
            .find(|r| r.message_id == item.message_id)
        {
            accounted_mids.insert(item.message_id.clone());
            let needs_routing = current_active_turn_id != Some(item.turn_id.as_str())
                || rec.dispatched_after_seq > boot_seq;
            if needs_routing && !is_evicted_by_ring_gap(rec.dispatched_after_seq, &item.turn_id) {
                already_dispatched.push((
                    rec.dispatched_after_seq,
                    idx,
                    AlreadyDispatchedTurn {
                        prompt: QueuedDriverPrompt {
                            turn_id: item.turn_id.clone(),
                            prompt: item.prompt.clone(),
                            message_ids: item.message_ids.clone(),
                            message_id: Some(item.message_id.clone()),
                        },
                        dispatched_after_seq: rec.dispatched_after_seq,
                        historical_recovery: false,
                        eligible_for_boot_activation: true,
                    },
                ));
            }
            continue;
        }
        let queued = QueuedDriverPrompt {
            turn_id: item.turn_id.clone(),
            prompt: item.prompt.clone(),
            message_ids: item.message_ids.clone(),
            message_id: Some(item.message_id.clone()),
        };
        match item.priority {
            DeferredPromptPriority::InterruptReplacement => {
                *pending_interrupt_replacement = Some(queued);
            }
            DeferredPromptPriority::HumanSteer => {
                pending_human_steers.push_back(queued);
            }
            DeferredPromptPriority::Queue => {
                pending_prompts.push_back(queued);
            }
        }
    }

    for (offset, rec) in effective_dispatched.iter().enumerate() {
        let _ = seen_prompt_ids.is_duplicate_and_record(Some(&rec.message_id));
        if accounted_mids.contains(&rec.message_id) {
            continue;
        }
        let Some(ref tid) = rec.turn_id else {
            continue;
        };
        if tid.is_empty() || is_evicted_by_ring_gap(rec.dispatched_after_seq, tid) {
            continue;
        }
        if settled_turn_ids.contains(tid) {
            // R19-01: Any settled turn NOT proven completely finished at or before
            // `confirmed_shim_cursor` (`boot_seq`) whose frames may still replay from the ring
            // enters `pending_turns` with `historical_recovery = true` so missing replies/tools
            // are recovered under their exact original `turn_id`!
            let finished_within_boot = settled_within_confirmed_cursor.contains(tid)
                || superseded_before_or_at_boot(rec.dispatched_after_seq, tid);
            if !finished_within_boot
                && reattach_latest_seq > boot_seq
                && current_active_turn_id != Some(tid.as_str())
            {
                already_dispatched.push((
                    rec.dispatched_after_seq,
                    persisted.len() + offset,
                    AlreadyDispatchedTurn {
                        prompt: QueuedDriverPrompt {
                            turn_id: tid.clone(),
                            prompt: String::new(),
                            message_ids: Vec::new(),
                            message_id: Some(rec.message_id.clone()),
                        },
                        dispatched_after_seq: rec.dispatched_after_seq,
                        historical_recovery: true,
                        eligible_for_boot_activation: false,
                    },
                ));
            }
            continue;
        }
        let predates_settlement =
            max_settled_shim_seq > 0 && rec.dispatched_after_seq < max_settled_shim_seq;
        let has_live_dispatch_proof = active_pending_dispatch_turn_ids.contains(tid);
        if predates_settlement && !has_live_dispatch_proof {
            // Causally proven to predate a persisted foreground settlement (`Idle`/`Closed`/
            // `Error`/`waiting:*`) with no active pending dispatch: never resurrect as live
            // `Running` at boot. Keep strictly as `historical_recovery` ONLY if unconfirmed
            // frames remain in the shim ring; otherwise prune completely so it cannot block
            // `pending_turns.front()`.
            if reattach_latest_seq > boot_seq
                && current_active_turn_id != Some(tid.as_str())
                && !superseded_before_or_at_boot(rec.dispatched_after_seq, tid)
            {
                already_dispatched.push((
                    rec.dispatched_after_seq,
                    persisted.len() + offset,
                    AlreadyDispatchedTurn {
                        prompt: QueuedDriverPrompt {
                            turn_id: tid.clone(),
                            prompt: String::new(),
                            message_ids: Vec::new(),
                            message_id: Some(rec.message_id.clone()),
                        },
                        dispatched_after_seq: rec.dispatched_after_seq,
                        historical_recovery: true,
                        eligible_for_boot_activation: false,
                    },
                ));
            }
            continue;
        }
        if persisted_status_settled_at_boot
            && rec.dispatched_after_seq <= boot_seq
            && !has_live_dispatch_proof
        {
            // Agent is already foreground-settled at boot (`Idle`/`Closed`/`Error`/`waiting:*`)
            // and this shim-only record has no active `pending_prompt_dispatches` or
            // `driver_deferred_prompts` provenance. Only route frames strictly as
            // `historical_recovery = true` if unconfirmed frames remain (`reattach_latest_seq >
            // boot_seq`) so benign notifications never synthesize a phantom `Running` turn;
            // otherwise prune completely.
            if reattach_latest_seq > boot_seq
                && current_active_turn_id != Some(tid.as_str())
                && !superseded_before_or_at_boot(rec.dispatched_after_seq, tid)
            {
                already_dispatched.push((
                    rec.dispatched_after_seq,
                    persisted.len() + offset,
                    AlreadyDispatchedTurn {
                        prompt: QueuedDriverPrompt {
                            turn_id: tid.clone(),
                            prompt: String::new(),
                            message_ids: Vec::new(),
                            message_id: Some(rec.message_id.clone()),
                        },
                        dispatched_after_seq: rec.dispatched_after_seq,
                        historical_recovery: true,
                        eligible_for_boot_activation: false,
                    },
                ));
            }
            continue;
        }
        if rec.dispatched_after_seq > boot_seq
            || (current_active_turn_id != Some(tid.as_str())
                && !superseded_before_or_at_boot(rec.dispatched_after_seq, tid))
        {
            let boot_eligible = !predates_settlement
                && (!persisted_status_settled_at_boot || has_live_dispatch_proof);
            already_dispatched.push((
                rec.dispatched_after_seq,
                persisted.len() + offset,
                AlreadyDispatchedTurn {
                    prompt: QueuedDriverPrompt {
                        turn_id: tid.clone(),
                        prompt: String::new(),
                        message_ids: Vec::new(),
                        message_id: Some(rec.message_id.clone()),
                    },
                    dispatched_after_seq: rec.dispatched_after_seq,
                    historical_recovery: false,
                    eligible_for_boot_activation: boot_eligible,
                },
            ));
        }
    }

    already_dispatched.sort_by_key(|(seq, idx, _)| (*seq, *idx));
    let replay_target_seq = if reattach_latest_seq > boot_seq {
        reattach_latest_seq
    } else {
        0
    };
    ReattachReplayRouter {
        pending_turns: already_dispatched.into_iter().map(|(_, _, q)| q).collect(),
        reattach_latest_seq,
        replay_target_seq,
    }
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

/// Bounded FIFO deduplicator for stable human prompt `message_id`s in provider drivers (R8-01).
#[derive(Debug, Default)]
pub struct PromptMessageIdDeduper {
    seen: std::collections::HashSet<String>,
    order: std::collections::VecDeque<String>,
}

impl PromptMessageIdDeduper {
    const MAX_ENTRIES: usize = 512;

    /// Returns `true` if `message_id` is `Some(non-empty)` and was already accepted by this driver
    /// session WITHOUT mutating the deduper.
    pub fn contains(&self, message_id: Option<&str>) -> bool {
        let Some(id) = message_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return false;
        };
        self.seen.contains(id)
    }

    /// Records `message_id` as accepted once queued or confirmed written to the peer.
    pub fn record(&mut self, message_id: Option<&str>) {
        let Some(id) = message_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return;
        };
        if self.seen.contains(id) {
            return;
        }
        if self.order.len() >= Self::MAX_ENTRIES
            && let Some(oldest) = self.order.pop_front()
        {
            self.seen.remove(&oldest);
        }
        let owned = id.to_string();
        self.seen.insert(owned.clone());
        self.order.push_back(owned);
    }

    /// Removes `message_id` when a confirmed write failure (`BrokenPipe` / `child_stdin_broken`)
    /// proves the peer never received it, allowing clean same-ID retries (R22-01).
    pub fn remove(&mut self, message_id: Option<&str>) {
        let Some(id) = message_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return;
        };
        if self.seen.remove(id) {
            self.order.retain(|k| k != id);
        }
    }

    /// Returns `true` if `message_id` is `Some(non-empty)` and was already accepted by this driver
    /// session; otherwise records it and returns `false`.
    pub fn is_duplicate_and_record(&mut self, message_id: Option<&str>) -> bool {
        if self.contains(message_id) {
            return true;
        }
        self.record(message_id);
        false
    }
}

/// Pre-write `(message_id, turn_id, provider_rpc_id)` binding retained when
/// `write_prompt_to_shim` returns `ShimError::WriteAckTimedOut` (uncertain / `InFlight`), so
/// late peer responses (whether arriving BEFORE or AFTER a same-ID retry) restore the exact
/// original turn instead of misattributing chunks to the previous turn (R23-01).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UncertainPromptDispatch {
    pub turn_id: String,
    pub message_id: Option<String>,
    pub prompt: String,
    pub message_ids: Vec<String>,
    pub rpc_key: Option<String>,
    pub rpc_u64: Option<u64>,
    pub is_mid_turn_inject: bool,
    pub codex_next_had_plan_collab: bool,
}

/// Bounded FIFO tracker of in-flight timed-out prompt writes per live driver session (R23-01 /
/// R25-01 / R25-02).
#[derive(Debug, Default, Clone)]
pub struct UncertainPromptTracker {
    entries: std::collections::VecDeque<UncertainPromptDispatch>,
    /// Authoritative `dispatched_after_seq` boundary already confirmed for an uncertain prompt
    /// whose delivery was verified (e.g. via `ConfirmUncertainPrompt`) while the driver had not
    /// yet consumed frames through `dispatched_after_seq` (R25-02). Keyed by `turn_id`.
    confirmed_after_seq: HashMap<String, u64>,
}

impl UncertainPromptTracker {
    const MAX_ENTRIES: usize = 64;

    pub fn record(&mut self, entry: UncertainPromptDispatch) {
        if let Some(ref mid) = entry.message_id {
            self.entries.retain(|e| {
                let drop_it = e.message_id.as_deref() == Some(mid.as_str());
                if drop_it {
                    self.confirmed_after_seq.remove(&e.turn_id);
                }
                !drop_it
            });
        }
        if self.entries.len() >= Self::MAX_ENTRIES
            && let Some(evicted) = self.entries.pop_front()
        {
            self.confirmed_after_seq.remove(&evicted.turn_id);
        }
        self.entries.push_back(entry);
    }

    pub fn push(&mut self, entry: UncertainPromptDispatch) {
        self.record(entry);
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn snapshot_entries(&self) -> Vec<UncertainPromptDispatch> {
        self.entries.iter().cloned().collect()
    }

    pub fn clear(&mut self) {
        self.entries.clear();
        self.confirmed_after_seq.clear();
    }

    pub fn take_by_message_id(&mut self, message_id: &str) -> Option<UncertainPromptDispatch> {
        let mid = message_id.trim();
        if mid.is_empty() {
            return None;
        }
        let pos = self
            .entries
            .iter()
            .position(|e| e.message_id.as_deref() == Some(mid))?;
        let removed = self.entries.remove(pos)?;
        self.confirmed_after_seq.remove(&removed.turn_id);
        Some(removed)
    }

    pub fn peek_by_turn_or_message_id(
        &self,
        turn_id: &str,
        message_id: &str,
    ) -> Option<&UncertainPromptDispatch> {
        let mid = message_id.trim();
        if !mid.is_empty()
            && let Some(found) = self
                .entries
                .iter()
                .find(|e| e.message_id.as_deref() == Some(mid))
        {
            return Some(found);
        }
        let tid = turn_id.trim();
        if tid.is_empty() {
            return None;
        }
        self.entries.iter().find(|e| e.turn_id == tid)
    }

    pub fn take_by_turn_or_message_id(
        &mut self,
        turn_id: &str,
        message_id: &str,
    ) -> Option<UncertainPromptDispatch> {
        if let Some(found) = self.take_by_message_id(message_id) {
            return Some(found);
        }
        let tid = turn_id.trim();
        if tid.is_empty() {
            return None;
        }
        let pos = self.entries.iter().position(|e| e.turn_id == tid)?;
        let removed = self.entries.remove(pos)?;
        self.confirmed_after_seq.remove(&removed.turn_id);
        Some(removed)
    }

    pub fn take_by_rpc_key(&mut self, rpc_key: &str) -> Option<UncertainPromptDispatch> {
        let pos = self
            .entries
            .iter()
            .position(|e| e.rpc_key.as_deref() == Some(rpc_key))?;
        let removed = self.entries.remove(pos)?;
        self.confirmed_after_seq.remove(&removed.turn_id);
        Some(removed)
    }

    pub fn contains_rpc_key(&self, rpc_key: &str) -> bool {
        self.entries
            .iter()
            .any(|e| e.rpc_key.as_deref() == Some(rpc_key))
    }

    pub fn take_by_rpc_u64(&mut self, rpc_id: u64) -> Option<UncertainPromptDispatch> {
        let pos = self
            .entries
            .iter()
            .position(|e| e.rpc_u64 == Some(rpc_id))?;
        let removed = self.entries.remove(pos)?;
        self.confirmed_after_seq.remove(&removed.turn_id);
        Some(removed)
    }

    pub fn contains_rpc_u64(&self, rpc_id: u64) -> bool {
        self.entries.iter().any(|e| e.rpc_u64 == Some(rpc_id))
    }

    pub fn take_front_new_turn(&mut self) -> Option<UncertainPromptDispatch> {
        let pos = self.entries.iter().position(|e| !e.is_mid_turn_inject)?;
        let removed = self.entries.remove(pos)?;
        self.confirmed_after_seq.remove(&removed.turn_id);
        Some(removed)
    }

    pub fn peek_front_new_turn(&self) -> Option<&UncertainPromptDispatch> {
        self.entries.iter().find(|e| !e.is_mid_turn_inject)
    }

    pub fn has_new_turn(&self) -> bool {
        self.entries.iter().any(|e| !e.is_mid_turn_inject)
    }

    pub fn contains_message_id(&self, message_id: Option<&str>) -> bool {
        let Some(mid) = message_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return false;
        };
        self.entries
            .iter()
            .any(|e| e.message_id.as_deref() == Some(mid))
    }

    pub fn mark_confirmed_delivered(
        &mut self,
        turn_id: &str,
        message_id: &str,
        dispatched_after_seq: u64,
    ) -> bool {
        let Some(entry_tid) = self
            .peek_by_turn_or_message_id(turn_id, message_id)
            .map(|u| u.turn_id.clone())
        else {
            return false;
        };
        self.confirmed_after_seq
            .insert(entry_tid, dispatched_after_seq);
        true
    }

    pub fn confirmed_after_seq_for(&self, turn_id: &str) -> Option<u64> {
        self.confirmed_after_seq.get(turn_id).copied()
    }

    pub fn front_confirmed_after_seq(&self) -> Option<u64> {
        self.peek_front_new_turn()
            .and_then(|u| self.confirmed_after_seq.get(&u.turn_id).copied())
    }

    /// Evaluates whether a stdout frame at `frame_seq` WITHOUT an explicit provider RPC ID is
    /// causally permitted to promote the front uncertain prompt given the surviving shim's
    /// authoritative [`UncertainPromptLedgerState`] (R24-02 / R25-01 / R25-03):
    /// - `Failed(_)`: purges the confirmed-unsent prompt and returns `AttributeToPriorTurn`.
    /// - `InFlight`: keeps the uncertain prompt intact and returns `AttributeToPriorTurn`.
    /// - `Unknown`: fail-closed `DeferAttribution` so callers hold the frame in
    ///   [`PendingAttributionBuffer`] WITHOUT mutating prior turn A or advancing SQLite cursor!
    /// - `Delivered { dispatched_after_seq }`:
    ///   - If `frame_seq <= dispatched_after_seq`, the frame causally preceded D's physical write
    ///     to `child_stdin` -> `AttributeToPriorTurn`.
    ///   - Strictly when `frame_seq > dispatched_after_seq` (or unsequenced), pops and returns
    ///     `Promote(u)`.
    pub fn try_resolve_front_new_turn_for_frame(
        &mut self,
        ledger_state: &UncertainPromptLedgerState,
        frame_seq: Option<u64>,
    ) -> UncertainFrameResolution {
        match ledger_state {
            UncertainPromptLedgerState::Failed(_) => {
                let _ = self.take_front_new_turn();
                UncertainFrameResolution::AttributeToPriorTurn
            }
            UncertainPromptLedgerState::InFlight => UncertainFrameResolution::AttributeToPriorTurn,
            UncertainPromptLedgerState::Unknown => UncertainFrameResolution::DeferAttribution,
            UncertainPromptLedgerState::Delivered {
                dispatched_after_seq,
            } => {
                if let (Some(fseq), Some(dseq)) = (frame_seq, *dispatched_after_seq)
                    && fseq <= dseq
                {
                    return UncertainFrameResolution::AttributeToPriorTurn;
                }
                match self.take_front_new_turn() {
                    Some(u) => UncertainFrameResolution::Promote(u),
                    None => UncertainFrameResolution::AttributeToPriorTurn,
                }
            }
        }
    }
}

/// Three-way frame attribution decision for stdout frames without an explicit provider RPC ID
/// arriving while [`UncertainPromptTracker`] holds an unresolved prompt (R24-02 / R25-01).
#[derive(Debug, Clone)]
pub enum UncertainFrameResolution {
    /// Confirmed `InFlight`, `Failed` (purged), or `Delivered` with `frame_seq <= dispatched_after_seq`:
    /// attribute frame strictly to the prior turn without activating the uncertain prompt.
    AttributeToPriorTurn,
    /// Confirmed `Delivered` with `frame_seq > dispatched_after_seq`: promote this uncertain
    /// prompt into the active turn and attribute the frame to it.
    Promote(UncertainPromptDispatch),
    /// Ledger status is `Unknown` (temporarily unqueryable): fail-closed hold this frame in
    /// [`PendingAttributionBuffer`] without modifying prior turn A or advancing `shim_cursor`!
    DeferAttribution,
}

static ATTRIBUTION_SPILL_SEQ: AtomicU64 = AtomicU64::new(1);

/// Configuration for deterministic cross-process pending attribution journaling keyed by
/// `(agent_id, shim_generation_id)` (R27-01 / R27-03).
#[derive(Debug, Clone)]
pub struct AttributionJournalConfig {
    pub dir: PathBuf,
    pub prefix: String,
    pub agent_id: String,
    pub shim_generation_id: String,
    pub shim_instance_id: Option<String>,
    pub exit_ledger_path: Option<String>,
}

/// Current supported format version for deterministic pending attribution journal files (`R28-04`).
pub const ATTRIBUTION_JOURNAL_VERSION: u32 = 1;

/// Header line persisted at line 1 of every deterministic pending attribution journal file
/// (R27-01 / R27-03 / R28-04).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AttributionJournalHeader {
    pub version: u32,
    pub agent_id: String,
    pub shim_generation_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shim_instance_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_ledger_path: Option<String>,
}

/// Metadata written on clean child exit / EOF while attribution is still `Unknown` so post-exit
/// recovery preserves original RPC identity, prompt bindings, and sequence bounds (R27-03).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PreservedExitMetadata {
    #[serde(default)]
    pub exit_code: Option<i32>,
    #[serde(default)]
    pub uncertain_prompts: Vec<UncertainPromptDispatch>,
    #[serde(default)]
    pub oldest_seq: Option<u64>,
    #[serde(default)]
    pub latest_seq: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AttributionJournalLine {
    Header(AttributionJournalHeader),
    Frame { frame: orbit_shim::ShimFrame },
    ExitPreserved(PreservedExitMetadata),
}

/// Lightweight streaming inspection summary of a persisted attribution journal on disk (O(1) RAM;
/// R27-01 / R27-03 / R28-01 / R28-04).
#[derive(Debug, Clone)]
pub struct InspectedAttributionJournal {
    pub path: PathBuf,
    pub header: AttributionJournalHeader,
    pub min_seq: Option<u64>,
    pub max_seq: Option<u64>,
    pub frame_count: usize,
    pub contiguous_from_min: bool,
    /// Compact sorted merged closed intervals `[lo, hi]` covered by valid frames in this journal.
    pub covered_intervals: Vec<(u64, u64)>,
    /// True if this journal contains conflicting duplicate frames or non-monotonic sequence numbers.
    pub has_conflict: bool,
    pub conflict_seq: Option<u64>,
    /// SHA-256 hex digest(s) of conflicting duplicate frames observed at `conflict_seq` (`R30-01`).
    pub conflict_digests: Vec<String>,
    pub exit_preserved: Option<PreservedExitMetadata>,
}

/// Sorts and merges overlapping or adjacent closed sequence intervals `[lo, hi]` in place (`R28-01`).
pub fn merge_seq_intervals(intervals: &mut Vec<(u64, u64)>) {
    intervals.retain(|(lo, hi)| lo <= hi);
    if intervals.len() <= 1 {
        return;
    }
    intervals.sort_unstable_by_key(|&(lo, hi)| (lo, hi));
    let mut write = 0usize;
    for read in 1..intervals.len() {
        let (lo, hi) = intervals[read];
        if lo <= intervals[write].1.saturating_add(1) {
            intervals[write].1 = intervals[write].1.max(hi);
        } else {
            write += 1;
            intervals[write] = (lo, hi);
        }
    }
    intervals.truncate(write + 1);
}

/// Computes all uncovered closed sub-intervals inside `[from_seq, to_seq]` given a (possibly
/// unsorted/unmerged) slice of covered intervals (`R28-01` / `R28-02`).
pub fn compute_missing_seq_intervals(
    from_seq: u64,
    to_seq: u64,
    covered: &[(u64, u64)],
) -> Vec<(u64, u64)> {
    if from_seq > to_seq {
        return Vec::new();
    }
    let mut merged: Vec<(u64, u64)> = covered
        .iter()
        .copied()
        .filter(|&(lo, hi)| lo <= hi && hi >= from_seq && lo <= to_seq)
        .map(|(lo, hi)| (lo.max(from_seq), hi.min(to_seq)))
        .collect();
    merge_seq_intervals(&mut merged);
    let mut missing = Vec::new();
    let mut cursor = from_seq;
    for (lo, hi) in merged {
        if lo > cursor {
            missing.push((cursor, lo.saturating_sub(1)));
        }
        if hi == u64::MAX {
            return missing;
        }
        cursor = cursor.max(hi.saturating_add(1));
        if cursor > to_seq {
            break;
        }
    }
    if cursor <= to_seq {
        missing.push((cursor, to_seq));
    }
    missing
}

/// Returns `true` iff `seq` falls inside any interval in `intervals`.
pub fn seq_intervals_contain(intervals: &[(u64, u64)], seq: u64) -> bool {
    intervals.iter().any(|&(lo, hi)| seq >= lo && seq <= hi)
}

pub fn push_seq_to_intervals(intervals: &mut Vec<(u64, u64)>, seq: u64) {
    if let Some(last) = intervals.last_mut()
        && seq >= last.0
        && seq <= last.1.saturating_add(1)
    {
        last.1 = last.1.max(seq);
        return;
    }
    intervals.push((seq, seq));
    if intervals.len() > 4 {
        merge_seq_intervals(intervals);
    }
}

pub fn shim_frame_sha256(frame: &orbit_shim::ShimFrame) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    match serde_json::to_vec(frame) {
        Ok(bytes) => hasher.update(&bytes),
        Err(_) => hasher.update(format!("{frame:?}").as_bytes()),
    }
    let digest = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

pub fn sha256_hex(digest: &[u8; 32]) -> String {
    let mut s = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut s, "{b:02x}");
    }
    s
}

/// Structured integrity/conflict error returned by [`AttributionJournalKWayStream`],
/// [`validate_attribution_journals_streaming_with_ring`], and [`ReattachJournalRingMerger`]
/// (`R29-01` / `R29-03` / `R29-05`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReattachMergeError {
    /// Two sources (persisted attribution journal vs live shim ring, or two journal entries)
    /// disagreed on the exact frame contents at `conflict_seq`.
    Conflict {
        conflict_seq: u64,
        journal_sha256: String,
        live_sha256: String,
        /// `true` iff `live_sha256` came from the authoritative live shim ring of the same
        /// physical shim instance (`R30-01`); `false` for journal-vs-journal/intra-journal conflicts.
        live_is_authoritative: bool,
        detail: String,
    },
    /// Journal format, version, monotonic ordering, upper-bound, or premature EOF integrity error.
    Integrity { seq: Option<u64>, detail: String },
}

impl ReattachMergeError {
    pub fn seq(&self) -> Option<u64> {
        match self {
            Self::Conflict { conflict_seq, .. } => Some(*conflict_seq),
            Self::Integrity { seq, .. } => *seq,
        }
    }

    pub fn is_conflict(&self) -> bool {
        matches!(self, Self::Conflict { .. })
    }

    pub fn journal_sha256(&self) -> Option<&str> {
        match self {
            Self::Conflict { journal_sha256, .. } => Some(journal_sha256.as_str()),
            Self::Integrity { .. } => None,
        }
    }

    pub fn live_sha256(&self) -> Option<&str> {
        match self {
            Self::Conflict { live_sha256, .. } => Some(live_sha256.as_str()),
            Self::Integrity { .. } => None,
        }
    }

    pub fn live_is_authoritative(&self) -> bool {
        match self {
            Self::Conflict {
                live_is_authoritative,
                ..
            } => *live_is_authoritative,
            Self::Integrity { .. } => false,
        }
    }
}

impl std::fmt::Display for ReattachMergeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Conflict {
                conflict_seq,
                journal_sha256,
                live_sha256,
                detail,
                ..
            } => write!(
                f,
                "{detail} (conflict_seq={conflict_seq}, journal_sha256={journal_sha256}, live_sha256={live_sha256})"
            ),
            Self::Integrity { detail, .. } => f.write_str(detail),
        }
    }
}

/// Emits a structured [`DriverEvent::ReattachFrameConflict`] followed by a matching
/// `[reattach_frame_gap_detected]` error [`DriverEvent::Notice`] across all 6 shim-backed
/// providers whenever [`ReattachJournalRingMerger`] detects a conflict or integrity failure
/// BEFORE delivering any conflicting frame (`R29-01` / `R29-03` / `R30-01`).
pub async fn emit_reattach_merge_failure(
    evt_tx: &mpsc::Sender<DriverEvent>,
    err: &ReattachMergeError,
    shim_generation_id: &str,
    shim_instance_id: Option<&str>,
    fallback_seq: u64,
) {
    let conflict_seq = err.seq().unwrap_or(fallback_seq).max(1);
    let message = format!(
        "[reattach_frame_gap_detected] Attribution journal merge/conflict error at seq {conflict_seq} (fail-closed): {err}"
    );
    let _ = evt_tx
        .send(DriverEvent::ReattachFrameConflict {
            conflict_seq,
            shim_generation_id: shim_generation_id.to_string(),
            shim_instance_id: shim_instance_id.unwrap_or("").trim().to_string(),
            journal_sha256: err.journal_sha256().map(ToOwned::to_owned),
            live_sha256: err.live_sha256().map(ToOwned::to_owned),
            live_is_authoritative: err.live_is_authoritative(),
            message: message.clone(),
        })
        .await;
    let _ = evt_tx
        .send(DriverEvent::Notice {
            level: "error".into(),
            message,
        })
        .await;
}

/// Outcome of popping one frame from [`ReplaySpillQueue`], explicitly separating local replay
/// exhaustion (`Exhausted`) from a shim UDS transport disconnect (R27-02).
#[derive(Debug)]
pub enum ReplayPopOutcome {
    Frame(orbit_shim::ShimFrame),
    Exhausted,
}

fn verify_private_regular_file(path: &std::path::Path) -> bool {
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        return false;
    };
    !meta.file_type().is_symlink() && meta.is_file()
}

/// Streaming O(1)-RAM inspection of a deterministic pending attribution journal file (R27-01 /
/// R27-03 / R28-01 / R28-04). Strictly validates `header.version == ATTRIBUTION_JOURNAL_VERSION`
/// on the first non-empty record; returns `None` if missing, symlinked, unreadable, or invalid.
pub fn inspect_attribution_journal(path: &std::path::Path) -> Option<InspectedAttributionJournal> {
    use std::io::BufRead;
    if !verify_private_regular_file(path) {
        return None;
    }
    let file = std::fs::File::open(path).ok()?;
    let mut reader = std::io::BufReader::new(file);
    let mut line = String::new();
    let mut header: Option<AttributionJournalHeader> = None;
    let mut min_seq: Option<u64> = None;
    let mut max_seq: Option<u64> = None;
    let mut prev_seq_frame: Option<(u64, orbit_shim::ShimFrame)> = None;
    let mut contiguous_from_min = true;
    let mut frame_count = 0usize;
    let mut covered_intervals: Vec<(u64, u64)> = Vec::new();
    let mut has_conflict = false;
    let mut conflict_seq: Option<u64> = None;
    let mut conflict_digests: Vec<String> = Vec::new();
    let mut exit_preserved: Option<PreservedExitMetadata> = None;

    loop {
        line.clear();
        let n = reader.read_line(&mut line).ok()?;
        if n == 0 {
            break;
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            continue;
        }
        let Ok(rec) = serde_json::from_str::<AttributionJournalLine>(trimmed) else {
            // Tolerate a truncated final line if the previous process died mid-write; stop scan.
            break;
        };
        match rec {
            AttributionJournalLine::Header(h) => {
                if h.version != ATTRIBUTION_JOURNAL_VERSION
                    || h.agent_id.trim().is_empty()
                    || h.shim_generation_id.trim().is_empty()
                {
                    return None;
                }
                if let Some(ref existing) = header {
                    if existing != &h {
                        return None;
                    }
                } else {
                    header = Some(h);
                }
            }
            AttributionJournalLine::Frame { frame } => {
                // Header MUST precede any frame record (R28-04).
                header.as_ref()?;
                if let Some(seq) = frame.seq() {
                    if let Some((prev_seq, ref prev_frame)) = prev_seq_frame {
                        if seq < prev_seq {
                            has_conflict = true;
                            conflict_seq.get_or_insert(seq);
                        } else if seq == prev_seq {
                            if prev_frame != &frame {
                                has_conflict = true;
                                if conflict_seq.is_none() || conflict_seq == Some(seq) {
                                    conflict_seq.get_or_insert(seq);
                                    for d in [
                                        sha256_hex(&shim_frame_sha256(prev_frame)),
                                        sha256_hex(&shim_frame_sha256(&frame)),
                                    ] {
                                        if !conflict_digests.contains(&d) {
                                            conflict_digests.push(d);
                                        }
                                    }
                                }
                            }
                            continue;
                        } else if seq != prev_seq.saturating_add(1) {
                            contiguous_from_min = false;
                        }
                    }
                    frame_count += 1;
                    min_seq = Some(min_seq.map_or(seq, |cur| cur.min(seq)));
                    max_seq = Some(max_seq.map_or(seq, |cur| cur.max(seq)));
                    push_seq_to_intervals(&mut covered_intervals, seq);
                    prev_seq_frame = Some((seq, frame));
                } else {
                    frame_count += 1;
                }
            }
            AttributionJournalLine::ExitPreserved(meta) => {
                header.as_ref()?;
                exit_preserved = Some(meta);
            }
        }
    }

    let header = header?;
    merge_seq_intervals(&mut covered_intervals);
    if covered_intervals.len() > 1 {
        contiguous_from_min = false;
    }
    Some(InspectedAttributionJournal {
        path: path.to_path_buf(),
        header,
        min_seq,
        max_seq,
        frame_count,
        contiguous_from_min,
        covered_intervals,
        has_conflict,
        conflict_seq,
        conflict_digests,
        exit_preserved,
    })
}

/// Summary of an O(k)-RAM streaming k-way validation pass across one or more persisted attribution
/// journals (`R28-01` / `R28-03` / `N28-01` / `R30-01`).
#[derive(Debug, Clone, Default)]
pub struct StreamingJournalValidation {
    pub covered_intervals: Vec<(u64, u64)>,
    pub unique_frame_count: usize,
    pub min_seq: Option<u64>,
    pub max_seq: Option<u64>,
    /// Observed SHA-256 hex digests at explicitly probed conflict sequence numbers (`O(|probes|)` RAM).
    pub observed_digests: HashMap<u64, String>,
}

#[derive(Debug)]
struct JournalStreamCursor {
    file: AttributionSpillFile,
    peeked: Option<orbit_shim::ShimFrame>,
    last_seq: Option<u64>,
    exhausted: bool,
}

impl JournalStreamCursor {
    fn open(path: PathBuf, after_seq: u64) -> Result<Self, String> {
        let file = AttributionSpillFile::open_persisted_journal_for_read(path, after_seq)?;
        Ok(Self {
            file,
            peeked: None,
            last_seq: None,
            exhausted: false,
        })
    }

    fn ensure_peeked(&mut self) -> Result<Option<&orbit_shim::ShimFrame>, String> {
        if self.peeked.is_none() && !self.exhausted {
            match self.file.read_next_frame()? {
                Some(frame) => {
                    if let Some(seq) = frame.seq() {
                        if let Some(prev) = self.last_seq
                            && seq < prev
                        {
                            return Err(format!(
                                "non-monotonic frame seq {seq} after {prev} in attribution journal {}",
                                self.file.path.display()
                            ));
                        }
                        self.last_seq = Some(seq);
                    }
                    self.peeked = Some(frame);
                }
                None => {
                    self.exhausted = true;
                }
            }
        }
        Ok(self.peeked.as_ref())
    }
}

/// O(k)-RAM ordered k-way streaming merger across one or more persisted attribution journal files
/// (`R28-01` / `R28-03` / `R28-04` / `N28-01` / `R29-05`).
/// - Holds strictly at most 1 peeked frame per journal file plus 1 previously emitted frame.
/// - Emits frames in strictly ascending `seq` order.
/// - Deduplicates identical same-seq frames (both within a single file and across overlapping files).
/// - Optionally enforces an authoritative upper sequence watermark (`max_seq_bound`), rejecting
///   any out-of-bounds frame `seq > max_seq_bound` fail-closed (`R29-05`).
/// - Immediately fails closed (`Err`) on conflicting same-seq frames, unsupported header version,
///   or non-monotonic sequence numbers!
#[derive(Debug)]
pub struct AttributionJournalKWayStream {
    cursors: Vec<JournalStreamCursor>,
    last_emitted: Option<(u64, orbit_shim::ShimFrame)>,
    max_seq_bound: Option<u64>,
    finished: bool,
}

impl AttributionJournalKWayStream {
    pub fn open(paths: &[PathBuf], after_seq: u64) -> Result<Self, String> {
        Self::open_bounded(paths, after_seq, None)
    }

    pub fn open_bounded(
        paths: &[PathBuf],
        after_seq: u64,
        max_seq_bound: Option<u64>,
    ) -> Result<Self, String> {
        let mut cursors = Vec::with_capacity(paths.len());
        for path in paths {
            cursors.push(JournalStreamCursor::open(path.clone(), after_seq)?);
        }
        let finished = cursors.is_empty();
        Ok(Self {
            cursors,
            last_emitted: None,
            max_seq_bound,
            finished,
        })
    }

    pub fn is_exhausted(&self) -> bool {
        self.finished
    }

    /// Peeks the lowest sequence number across all non-exhausted journal cursors without consuming
    /// any frame (`O(k)` RAM). Returns `Ok(None)` when exhausted or when an unsequenced frame is next.
    pub fn peek_next_seq_checked(&mut self) -> Result<Option<u64>, ReattachMergeError> {
        if self.finished {
            return Ok(None);
        }
        let mut any_frame = false;
        let mut min_seq: Option<u64> = None;
        for cursor in &mut self.cursors {
            let last_seq_hint = cursor.last_seq;
            let frame_opt =
                cursor
                    .ensure_peeked()
                    .map_err(|detail| ReattachMergeError::Integrity {
                        seq: last_seq_hint,
                        detail,
                    })?;
            if let Some(frame) = frame_opt {
                any_frame = true;
                let Some(seq) = frame.seq() else {
                    return Ok(None);
                };
                min_seq = Some(min_seq.map_or(seq, |cur| cur.min(seq)));
            }
        }
        if !any_frame {
            self.finished = true;
            return Ok(None);
        }
        Ok(min_seq)
    }

    pub fn peek_next_seq(&mut self) -> Result<Option<u64>, String> {
        self.peek_next_seq_checked().map_err(|e| e.to_string())
    }

    /// Streams the next merged, deduplicated, conflict-checked frame in ascending `seq` order,
    /// returning a structured [`ReattachMergeError`] on conflict or integrity violation.
    pub fn next_frame_checked(&mut self) -> Result<ReplayPopOutcome, ReattachMergeError> {
        loop {
            if self.finished {
                return Ok(ReplayPopOutcome::Exhausted);
            }
            let mut min_seq: Option<u64> = None;
            let mut first_unsequenced_idx: Option<usize> = None;
            for (idx, cursor) in self.cursors.iter_mut().enumerate() {
                let last_seq_hint = cursor.last_seq;
                let frame_opt =
                    cursor
                        .ensure_peeked()
                        .map_err(|detail| ReattachMergeError::Integrity {
                            seq: last_seq_hint,
                            detail,
                        })?;
                if let Some(frame) = frame_opt {
                    match frame.seq() {
                        Some(seq) => {
                            min_seq = Some(min_seq.map_or(seq, |cur| cur.min(seq)));
                        }
                        None => {
                            if first_unsequenced_idx.is_none() {
                                first_unsequenced_idx = Some(idx);
                            }
                        }
                    }
                }
            }
            if let Some(uidx) = first_unsequenced_idx {
                if let Some(frame) = self.cursors[uidx].peeked.take() {
                    return Ok(ReplayPopOutcome::Frame(frame));
                }
                continue;
            }
            let Some(target_seq) = min_seq else {
                self.finished = true;
                return Ok(ReplayPopOutcome::Exhausted);
            };
            if let Some(max_seq) = self.max_seq_bound
                && target_seq > max_seq
            {
                return Err(ReattachMergeError::Integrity {
                    seq: Some(target_seq),
                    detail: format!(
                        "out-of-bounds frame seq {target_seq} exceeds authoritative exit watermark {max_seq} in persisted attribution journals"
                    ),
                });
            }

            let mut canonical: Option<orbit_shim::ShimFrame> = None;
            for cursor in &mut self.cursors {
                while cursor
                    .ensure_peeked()
                    .map_err(|detail| ReattachMergeError::Integrity {
                        seq: Some(target_seq),
                        detail,
                    })?
                    .and_then(orbit_shim::ShimFrame::seq)
                    == Some(target_seq)
                {
                    let Some(frame) = cursor.peeked.take() else {
                        break;
                    };
                    if let Some(ref canon) = canonical {
                        if canon != &frame {
                            let j_sha = sha256_hex(&shim_frame_sha256(canon));
                            let alt_sha = sha256_hex(&shim_frame_sha256(&frame));
                            return Err(ReattachMergeError::Conflict {
                                conflict_seq: target_seq,
                                journal_sha256: j_sha,
                                live_sha256: alt_sha,
                                live_is_authoritative: false,
                                detail: format!(
                                    "conflicting duplicate frame at seq {target_seq} in attribution journal {}",
                                    cursor.file.path.display()
                                ),
                            });
                        }
                    } else {
                        canonical = Some(frame);
                    }
                }
            }
            let Some(chosen) = canonical else {
                continue;
            };
            if let Some((prev_seq, ref prev_frame)) = self.last_emitted {
                if target_seq < prev_seq {
                    return Err(ReattachMergeError::Integrity {
                        seq: Some(target_seq),
                        detail: format!(
                            "out-of-order attribution journal frame seq {target_seq} after {prev_seq}"
                        ),
                    });
                }
                if target_seq == prev_seq {
                    if prev_frame != &chosen {
                        let j_sha = sha256_hex(&shim_frame_sha256(prev_frame));
                        let alt_sha = sha256_hex(&shim_frame_sha256(&chosen));
                        return Err(ReattachMergeError::Conflict {
                            conflict_seq: target_seq,
                            journal_sha256: j_sha,
                            live_sha256: alt_sha,
                            live_is_authoritative: false,
                            detail: format!(
                                "conflicting duplicate frame at seq {target_seq} across attribution journals"
                            ),
                        });
                    }
                    continue;
                }
            }
            self.last_emitted = Some((target_seq, chosen.clone()));
            return Ok(ReplayPopOutcome::Frame(chosen));
        }
    }

    /// Streams the next merged, deduplicated, conflict-checked frame in ascending `seq` order.
    pub fn next_frame(&mut self) -> Result<ReplayPopOutcome, String> {
        self.next_frame_checked().map_err(|e| e.to_string())
    }
}

/// Pass-1 O(k)-RAM streaming scan over `paths` (for frames `seq > after_seq`), verifying both
/// journal-vs-journal consistency AND optional overlap against the surviving shim's <= 256 live
/// ring digests (`R28-01` / `R28-04` / `R29-01` / `R29-03` / `R30-01`). Also captures frame
/// SHA-256 digests strictly for the bounded `digest_probe_seqs` set (persisted conflict seqs).
pub fn validate_attribution_journals_streaming_with_ring(
    paths: &[PathBuf],
    after_seq: u64,
    ring_digests: &HashMap<u64, [u8; 32]>,
    digest_probe_seqs: &std::collections::HashSet<u64>,
) -> Result<StreamingJournalValidation, ReattachMergeError> {
    let mut stream = AttributionJournalKWayStream::open(paths, after_seq)
        .map_err(|detail| ReattachMergeError::Integrity { seq: None, detail })?;
    let mut out = StreamingJournalValidation::default();
    while let ReplayPopOutcome::Frame(frame) = stream.next_frame_checked()? {
        out.unique_frame_count += 1;
        if let Some(seq) = frame.seq() {
            let needs_probe = digest_probe_seqs.contains(&seq);
            let live_digest_opt = ring_digests.get(&seq);
            if live_digest_opt.is_some() || needs_probe {
                let journal_digest = shim_frame_sha256(&frame);
                if let Some(live_digest) = live_digest_opt
                    && &journal_digest != live_digest
                {
                    return Err(ReattachMergeError::Conflict {
                        conflict_seq: seq,
                        journal_sha256: sha256_hex(&journal_digest),
                        live_sha256: sha256_hex(live_digest),
                        live_is_authoritative: true,
                        detail: format!(
                            "conflicting frame at seq {seq} between persisted attribution journal and live shim ring"
                        ),
                    });
                }
                if needs_probe {
                    out.observed_digests
                        .insert(seq, sha256_hex(&journal_digest));
                }
            }
            out.min_seq = Some(out.min_seq.map_or(seq, |cur| cur.min(seq)));
            out.max_seq = Some(out.max_seq.map_or(seq, |cur| cur.max(seq)));
            push_seq_to_intervals(&mut out.covered_intervals, seq);
        }
    }
    merge_seq_intervals(&mut out.covered_intervals);
    Ok(out)
}

/// Pass-1 O(k)-RAM streaming scan over `paths` (for frames `seq > after_seq`), returning merged
/// covered intervals and immediately failing closed on any same-seq conflict, unsupported version,
/// or non-monotonic journal (`R28-01` / `R28-04`).
pub fn validate_attribution_journals_streaming(
    paths: &[PathBuf],
    after_seq: u64,
) -> Result<StreamingJournalValidation, String> {
    validate_attribution_journals_streaming_with_ring(
        paths,
        after_seq,
        &HashMap::new(),
        &std::collections::HashSet::new(),
    )
    .map_err(|e| e.to_string())
}

/// Pass-1 O(k)-RAM strict contiguity, conflict, and authoritative upper-bound verification for
/// dead-shim offline recovery (`R28-03` / `N28-01` / `R29-05` / `R30-01`): verifies EVERY single
/// integer sequence number in `[from_seq..=through_seq]` is covered with zero head/internal/tail
/// holes, zero same-seq conflicts, AND zero out-of-bounds frames strictly greater than
/// `through_seq`, while optionally capturing SHA-256 digests at `digest_probe_seqs`.
pub fn verify_attribution_journals_full_range_with_digests(
    paths: &[PathBuf],
    from_seq: u64,
    through_seq: u64,
    digest_probe_seqs: &std::collections::HashSet<u64>,
) -> Result<(usize, HashMap<u64, String>), String> {
    let mut observed_digests = HashMap::new();
    if from_seq > through_seq {
        // R29-05: Even when no frames are required in `[from_seq..=through_seq]`, still verify
        // that matched journals contain ZERO out-of-bounds frames strictly after `through_seq`!
        let mut stream =
            AttributionJournalKWayStream::open_bounded(paths, through_seq, Some(through_seq))?;
        while let ReplayPopOutcome::Frame(_) = stream.next_frame()? {}
        return Ok((0, observed_digests));
    }
    let mut stream = AttributionJournalKWayStream::open_bounded(
        paths,
        from_seq.saturating_sub(1),
        Some(through_seq),
    )?;
    let mut expected = from_seq;
    let mut verified = 0usize;
    while expected <= through_seq {
        match stream.next_frame()? {
            ReplayPopOutcome::Frame(frame) => {
                let Some(seq) = frame.seq() else {
                    continue;
                };
                if seq < expected {
                    continue;
                }
                if seq > expected {
                    return Err(format!(
                        "missing frame(s) {expected}..={} in persisted attribution journals (expected contiguous {from_seq}..={through_seq})",
                        seq.saturating_sub(1)
                    ));
                }
                if digest_probe_seqs.contains(&seq) {
                    observed_digests.insert(seq, sha256_hex(&shim_frame_sha256(&frame)));
                }
                verified += 1;
                if expected == u64::MAX {
                    break;
                }
                expected = expected.saturating_add(1);
            }
            ReplayPopOutcome::Exhausted => {
                return Err(format!(
                    "missing tail frame(s) {expected}..={through_seq} in persisted attribution journals (expected contiguous {from_seq}..={through_seq})"
                ));
            }
        }
    }
    // R29-05: Drain remaining stream under `max_seq_bound = Some(through_seq)` so any frame
    // strictly after `through_seq` (e.g. forged seq 9/10 past exit watermark 8) fails closed!
    while let ReplayPopOutcome::Frame(_) = stream.next_frame()? {}
    Ok((verified, observed_digests))
}

pub fn verify_attribution_journals_full_range(
    paths: &[PathBuf],
    from_seq: u64,
    through_seq: u64,
) -> Result<usize, String> {
    verify_attribution_journals_full_range_with_digests(
        paths,
        from_seq,
        through_seq,
        &std::collections::HashSet::new(),
    )
    .map(|(n, _)| n)
}

/// Action returned by [`ReattachJournalRingMerger::accept_ring_frame`] when reconciling a live
/// `shim.rx` frame against cold-reattach persisted attribution journals (`R28-01` / `R29-01`).
#[derive(Debug)]
pub enum RingFrameAction {
    Emit(orbit_shim::ShimFrame),
    SkipDuplicate,
}

/// Strict O(k)-RAM lock-step two-pointer merger reconciling multi-segment persisted attribution
/// journals with the surviving shim's live 256-frame `shim.rx` replay ring across all 6 providers
/// (`R28-01` / `R28-04` / `R29-01` / `R29-03`).
/// - Pure pre-ring journal prefix (`j_seq < ring_earliest_seq`, or when `ring_earliest_seq == 0`)
///   streams immediately in ascending order without blocking on `shim.rx`.
/// - Once `j_seq >= ring_earliest_seq` (overlapping the live shim ring), NEVER emits journal frames
///   ahead of `shim.rx`: instead pairs every overlapping frame `(journal_frame, live_frame)` at the
///   exact sequence number `s` BEFORE emitting `s` or any subsequent frame (including end-of-turn
///   RPCs!), emitting once when identical and immediately failing closed with a structured
///   [`ReattachMergeError::Conflict`] carrying `(conflict_seq, journal_sha256, live_sha256)` on any
///   mismatch — using zero digest HashMap (strictly O(k) RAM).
/// - When journals have a disjoint hole covered by the ring (e.g. journals `5..=261`, `300..=517`
///   with ring `262..=517`), emits `5..=261` from journal, pauses at `300 >= 262`, emits `262..=299`
///   from `shim.rx`, and lock-step verifies `300..=517` before handing off to live tail `518+`.
#[derive(Debug, Default)]
pub struct ReattachJournalRingMerger {
    journal: Option<AttributionJournalKWayStream>,
    last_delivered_seq: u64,
    ring_earliest_seq: u64,
    ring_latest_seq: u64,
    held_ring_frame: Option<orbit_shim::ShimFrame>,
    required_frame_digests: HashMap<u64, RequiredFrameDigestCheck>,
}

impl ReattachJournalRingMerger {
    pub fn from_reattach_state(
        is_reattached: bool,
        paths: &[PathBuf],
        boot_seq: u64,
        ring_earliest_seq: u64,
        ring_latest_seq: u64,
    ) -> Result<Self, ReattachMergeError> {
        let journal = if is_reattached && !paths.is_empty() {
            Some(
                AttributionJournalKWayStream::open(paths, boot_seq)
                    .map_err(|detail| ReattachMergeError::Integrity { seq: None, detail })?,
            )
        } else {
            None
        };
        Ok(Self {
            journal,
            last_delivered_seq: boot_seq,
            ring_earliest_seq,
            ring_latest_seq,
            held_ring_frame: None,
            required_frame_digests: HashMap::new(),
        })
    }

    pub fn with_required_frame_digests(
        mut self,
        required_frame_digests: HashMap<u64, RequiredFrameDigestCheck>,
    ) -> Self {
        self.required_frame_digests = required_frame_digests;
        self
    }

    fn verify_required_digest(
        &self,
        frame: &orbit_shim::ShimFrame,
        from_live_ring: bool,
    ) -> Result<(), ReattachMergeError> {
        let Some(seq) = frame.seq() else {
            return Ok(());
        };
        let Some(check) = self.required_frame_digests.get(&seq) else {
            return Ok(());
        };
        let cand = sha256_hex(&shim_frame_sha256(frame));
        if let Some(expected) = check
            .expected_sha256
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            // R31-03: Authoritative `expected_sha256` from the live shim ring is the sole
            // truth for this sequence — NEVER reject it due to a stale matching entry in
            // `rejected_sha256s` from an earlier journal-only dispute.
            if !cand.eq_ignore_ascii_case(expected) {
                return Err(ReattachMergeError::Conflict {
                    conflict_seq: seq,
                    journal_sha256: cand,
                    live_sha256: expected.to_string(),
                    live_is_authoritative: true,
                    detail: format!(
                        "reattached frame at seq {seq} disagrees with persisted authoritative conflict digest"
                    ),
                });
            }
            return Ok(());
        }
        if !check.rejected_sha256s.is_empty() {
            if !from_live_ring
                && check
                    .rejected_sha256s
                    .iter()
                    .any(|r| r.trim().eq_ignore_ascii_case(&cand))
            {
                return Err(ReattachMergeError::Conflict {
                    conflict_seq: seq,
                    journal_sha256: cand,
                    live_sha256: String::new(),
                    live_is_authoritative: false,
                    detail: format!(
                        "reattached journal frame at seq {seq} matches previously disputed conflict digest without live-ring authority"
                    ),
                });
            }
            return Ok(());
        }
        // R31-01: Legacy conflict without structured digests MUST fail closed unless adjudicated
        // directly by the authoritative same-instance live shim ring!
        if check.require_live_ring_if_unconstrained && !from_live_ring {
            return Err(ReattachMergeError::Conflict {
                conflict_seq: seq,
                journal_sha256: cand,
                live_sha256: String::new(),
                live_is_authoritative: false,
                detail: format!(
                    "reattached journal frame at seq {seq} cannot resolve legacy conflict without persisted digest or live-ring authority"
                ),
            });
        }
        Ok(())
    }

    fn has_live_ring(&self) -> bool {
        self.ring_earliest_seq > 0 && self.ring_latest_seq >= self.ring_earliest_seq
    }

    pub fn has_pending_local_or_held(&self) -> bool {
        self.journal.as_ref().is_some_and(|j| !j.is_exhausted()) || self.held_ring_frame.is_some()
    }

    /// Returns `true` ONLY when the next frame should be popped directly from the persisted journal
    /// stream BEFORE reading `shim.rx`:
    /// - When a ring frame `held_seq` is already held: ONLY while `j_seq < held_seq` (strictly
    ///   less, so `j_seq == held_seq` proceeds to lock-step comparison in [`Self::accept_ring_frame`]).
    /// - When no ring frame is held and a live ring is present (`ring_earliest_seq > 0`): ONLY for
    ///   strictly pre-ring journal frames (`j_seq < ring_earliest_seq`), NEVER emitting overlapping
    ///   frames `j_seq >= ring_earliest_seq` ahead of `shim.rx` (`R29-01`)!
    /// - When no live ring bounds exist (`ring_earliest_seq == 0`, e.g. mock sockets): drains
    ///   journal frames immediately without blocking.
    pub fn should_pop_journal_before_ring(&mut self) -> Result<bool, ReattachMergeError> {
        let Some(ref mut journal) = self.journal else {
            return Ok(false);
        };
        let next_seq_opt = journal.peek_next_seq_checked()?;
        if journal.is_exhausted() {
            self.journal = None;
            return Ok(false);
        }
        let Some(j_seq) = next_seq_opt else {
            return Ok(true);
        };
        if let Some(held_seq) = self
            .held_ring_frame
            .as_ref()
            .and_then(orbit_shim::ShimFrame::seq)
        {
            return Ok(j_seq < held_seq);
        }
        if self.has_live_ring() {
            return Ok(j_seq < self.ring_earliest_seq);
        }
        Ok(true)
    }

    /// Pops one frame from the merged persisted journal stream.
    pub fn pop_next_journal_frame(&mut self) -> Result<ReplayPopOutcome, ReattachMergeError> {
        let popped = {
            let Some(ref mut journal) = self.journal else {
                return Ok(ReplayPopOutcome::Exhausted);
            };
            let res = journal.next_frame_checked()?;
            if journal.is_exhausted() {
                self.journal = None;
            }
            res
        };
        match popped {
            ReplayPopOutcome::Frame(frame) => {
                self.verify_required_digest(&frame, false)?;
                if let Some(seq) = frame.seq() {
                    self.last_delivered_seq = self.last_delivered_seq.max(seq);
                }
                Ok(ReplayPopOutcome::Frame(frame))
            }
            ReplayPopOutcome::Exhausted => {
                self.journal = None;
                Ok(ReplayPopOutcome::Exhausted)
            }
        }
    }

    /// Handles `shim.rx` reaching EOF (`None`): fails closed if unverified overlapping journal
    /// frames (`j_seq >= ring_earliest_seq`) remain unread instead of emitting unverified data
    /// (`R29-01`), otherwise drains any pre-ring / mock-socket journal frames cleanly.
    pub fn on_rx_eof(&mut self) -> Result<ReplayPopOutcome, ReattachMergeError> {
        if let Some(ref mut journal) = self.journal {
            let next_seq_opt = journal.peek_next_seq_checked()?;
            if journal.is_exhausted() {
                self.journal = None;
                return Ok(ReplayPopOutcome::Exhausted);
            }
            if let Some(j_seq) = next_seq_opt
                && self.has_live_ring()
                && j_seq >= self.ring_earliest_seq
            {
                return Err(ReattachMergeError::Integrity {
                    seq: Some(j_seq),
                    detail: format!(
                        "shim stream ended before verifying overlapping persisted journal frame at seq {j_seq}"
                    ),
                });
            }
            return self.pop_next_journal_frame();
        }
        Ok(ReplayPopOutcome::Exhausted)
    }

    /// Returns `true` when the next receive iteration should pull locally (either a strictly
    /// pre-ring/pre-held journal frame or a previously held `shim.rx` frame) BEFORE polling `shim.rx`.
    pub fn should_pop_before_rx(&mut self) -> Result<bool, ReattachMergeError> {
        if self.should_pop_journal_before_ring()? {
            return Ok(true);
        }
        Ok(self.held_ring_frame.is_some())
    }

    /// Executes one local pull step (matching [`Self::should_pop_before_rx`]), returning:
    /// - `Ok(Some(RingFrameAction::Emit(frame)))` to process `frame`,
    /// - `Ok(Some(RingFrameAction::SkipDuplicate))` or `Ok(None)` to loop back to `select!`,
    /// - `Err(err)` on any journal conflict, version error, or lock-step ring-vs-journal mismatch.
    pub fn pop_ready_before_rx(&mut self) -> Result<Option<RingFrameAction>, ReattachMergeError> {
        if self.should_pop_journal_before_ring()? {
            return match self.pop_next_journal_frame()? {
                ReplayPopOutcome::Frame(frame) => Ok(Some(RingFrameAction::Emit(frame))),
                ReplayPopOutcome::Exhausted => Ok(Some(RingFrameAction::SkipDuplicate)),
            };
        }
        if let Some(held) = self.take_held_ring_frame() {
            return Ok(Some(self.accept_ring_frame(held)?));
        }
        Ok(None)
    }

    /// Pops a previously held `shim.rx` frame (held while draining earlier journal frames) so the
    /// receive loop processes it before polling `shim.rx` again.
    pub fn take_held_ring_frame(&mut self) -> Option<orbit_shim::ShimFrame> {
        self.held_ring_frame.take()
    }

    /// Reconciles one frame arriving from `shim.rx` in strict lock-step against any pending merged
    /// journal frame BEFORE emission, enforcing exact ascending order, zero duplicates, and
    /// immediate pre-emission conflict blocking (`R28-01` / `R29-01` / `R29-03`).
    pub fn accept_ring_frame(
        &mut self,
        frame: orbit_shim::ShimFrame,
    ) -> Result<RingFrameAction, ReattachMergeError> {
        if matches!(frame, orbit_shim::ShimFrame::Exited { .. }) {
            if let Some(ref mut journal) = self.journal {
                let next_seq_opt = journal.peek_next_seq_checked()?;
                if journal.is_exhausted() {
                    self.journal = None;
                } else {
                    if let Some(j_seq) = next_seq_opt
                        && self.has_live_ring()
                        && j_seq >= self.ring_earliest_seq
                    {
                        return Err(ReattachMergeError::Integrity {
                            seq: Some(j_seq),
                            detail: format!(
                                "surviving shim exited before verifying overlapping persisted journal frame at seq {j_seq}"
                            ),
                        });
                    }
                    if let ReplayPopOutcome::Frame(j_frame) = self.pop_next_journal_frame()? {
                        self.held_ring_frame = Some(frame);
                        return Ok(RingFrameAction::Emit(j_frame));
                    }
                }
            }
            return Ok(RingFrameAction::Emit(frame));
        }

        if let Some(seq) = frame.seq() {
            if let Some(ref mut journal) = self.journal
                && let Some(j_seq) = journal.peek_next_seq_checked()?
            {
                if j_seq == seq {
                    if let ReplayPopOutcome::Frame(j_frame) = journal.next_frame_checked()?
                        && j_frame != frame
                    {
                        let journal_sha256 = sha256_hex(&shim_frame_sha256(&j_frame));
                        let live_sha256 = sha256_hex(&shim_frame_sha256(&frame));
                        return Err(ReattachMergeError::Conflict {
                            conflict_seq: seq,
                            journal_sha256,
                            live_sha256,
                            live_is_authoritative: true,
                            detail: format!(
                                "conflicting frame at seq {seq} between persisted attribution journal and live shim ring"
                            ),
                        });
                    }
                    if journal.is_exhausted() {
                        self.journal = None;
                    }
                    self.verify_required_digest(&frame, true)?;
                    self.last_delivered_seq = self.last_delivered_seq.max(seq);
                    return Ok(RingFrameAction::Emit(frame));
                }
                if j_seq < seq
                    && let ReplayPopOutcome::Frame(j_frame) = self.pop_next_journal_frame()?
                {
                    self.held_ring_frame = Some(frame);
                    return Ok(RingFrameAction::Emit(j_frame));
                }
            }
            self.verify_required_digest(&frame, true)?;
            self.last_delivered_seq = self.last_delivered_seq.max(seq);
        }
        Ok(RingFrameAction::Emit(frame))
    }

    pub fn clear(&mut self) {
        self.journal = None;
        self.held_ring_frame = None;
    }
}

/// Loads all frames with `seq > after_seq` (or unsequenced) from a verified attribution journal
/// file in strict ascending, deduplicated, version-checked order.
pub fn load_attribution_journal_frames(
    path: &std::path::Path,
    after_seq: u64,
) -> Result<Vec<orbit_shim::ShimFrame>, String> {
    let mut stream =
        AttributionJournalKWayStream::open(std::slice::from_ref(&path.to_path_buf()), after_seq)?;
    let mut out = Vec::new();
    while let ReplayPopOutcome::Frame(frame) = stream.next_frame()? {
        out.push(frame);
    }
    Ok(out)
}

/// Lists all valid persisted attribution journals in `dir` matching `prefix` (`pending_attr_<hash>`),
/// sorted in ascending `(min_seq, filename)` order (R27-01 / R27-03).
pub fn list_attribution_journals(
    dir: &std::path::Path,
    prefix: &str,
) -> Vec<InspectedAttributionJournal> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let needle = format!("{prefix}_");
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !name.starts_with(&needle) || !name.ends_with(".jsonl") {
            continue;
        }
        if let Some(inspected) = inspect_attribution_journal(&path) {
            out.push(inspected);
        }
    }
    out.sort_by(|a, b| {
        a.min_seq
            .unwrap_or(u64::MAX)
            .cmp(&b.min_seq.unwrap_or(u64::MAX))
            .then_with(|| a.path.cmp(&b.path))
    });
    out
}

/// Deletes persisted attribution journals matching `prefix` in `dir` whose frames are completely
/// covered by `confirmed_cursor` (`max_seq <= confirmed_cursor`, or empty with no `ExitPreserved`),
/// returning the number of removed files (R27-01 / R27-03).
pub fn cleanup_confirmed_attribution_journals(
    dir: &std::path::Path,
    prefix: &str,
    confirmed_cursor: u64,
) -> usize {
    let mut removed = 0usize;
    for j in list_attribution_journals(dir, prefix) {
        let covered = match j.max_seq {
            Some(max_s) => max_s <= confirmed_cursor,
            None => j.frame_count == 0 && j.exit_preserved.is_none(),
        };
        if covered && std::fs::remove_file(&j.path).is_ok() {
            removed += 1;
        }
    }
    removed
}

/// Ordered NDJSON spill / deterministic cross-process journal file backing
/// [`PendingAttributionBuffer`] and [`ReplaySpillQueue`] (R26-03 / R27-01 / R27-02 / R27-03 / R27-04).
#[derive(Debug)]
struct AttributionSpillFile {
    path: PathBuf,
    writer: Option<std::fs::File>,
    reader: Option<std::io::BufReader<std::fs::File>>,
    /// Number of frames waiting to be read from `seek_start_offset` on replay.
    spilled_count: usize,
    /// Total frames written into this file from byte 0 (includes RAM-cached head in journal mode).
    total_written_frames: usize,
    /// Remaining frames to pop before EOF (known for in-process writes; `None` for cold-reattach
    /// streaming reads that terminate strictly at EOF).
    remaining_count: Option<usize>,
    /// Total bytes written to this file (enforces `max_spill_bytes` cap).
    spilled_bytes: u64,
    /// Byte offset right after the header line (where frame #1 begins).
    first_frame_offset: u64,
    /// Byte offset where online tail replay begins (right after the RAM-resident `1..=512` head).
    seek_start_offset: u64,
    /// Skip any frame with `seq <= after_seq_filter` during cold-reattach journal replay.
    after_seq_filter: u64,
    /// `true` when lines use `AttributionJournalLine` JSON envelope; `false` for legacy raw frames.
    journal_envelope: bool,
    /// `true` for process-local temp spill files (`with_limits`); `false` for deterministic
    /// cross-process journals reclaimed by `orbit-daemon` strictly after cursor commit.
    unlink_on_drop: bool,
}

impl AttributionSpillFile {
    fn create_temp_in(dir: &std::path::Path) -> Result<Self, String> {
        use std::fs::OpenOptions;
        let pid = std::process::id();
        for _ in 0..16 {
            let seq = ATTRIBUTION_SPILL_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let path = dir.join(format!(".orbit-attr-spill-{pid}-{seq}.jsonl"));
            let mut opts = OpenOptions::new();
            opts.create_new(true).read(true).write(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600);
            }
            match opts.open(&path) {
                Ok(file) => {
                    return Ok(Self {
                        path,
                        writer: Some(file),
                        reader: None,
                        spilled_count: 0,
                        total_written_frames: 0,
                        remaining_count: None,
                        spilled_bytes: 0,
                        first_frame_offset: 0,
                        seek_start_offset: 0,
                        after_seq_filter: 0,
                        journal_envelope: false,
                        unlink_on_drop: true,
                    });
                }
                Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(err) => {
                    return Err(format!(
                        "failed to create pending attribution spill file {}: {err}",
                        path.display()
                    ));
                }
            }
        }
        Err(format!(
            "failed to allocate unique pending attribution spill file in {}",
            dir.display()
        ))
    }

    fn create_persistent_journal(
        cfg: &AttributionJournalConfig,
        first_seq: u64,
        max_spill_bytes: u64,
    ) -> Result<Self, String> {
        use std::fs::OpenOptions;
        use std::io::Write;
        let header = AttributionJournalHeader {
            version: ATTRIBUTION_JOURNAL_VERSION,
            agent_id: cfg.agent_id.clone(),
            shim_generation_id: cfg.shim_generation_id.clone(),
            shim_instance_id: cfg.shim_instance_id.clone(),
            exit_ledger_path: cfg.exit_ledger_path.clone(),
        };
        let mut header_line = serde_json::to_string(&AttributionJournalLine::Header(header))
            .map_err(|err| format!("failed to serialize attribution journal header: {err}"))?;
        header_line.push('\n');
        let header_len = header_line.len() as u64;
        if header_len > max_spill_bytes {
            return Err(format!(
                "pending attribution disk spill limit ({max_spill_bytes} bytes) exceeded"
            ));
        }

        for attempt in 0..32u32 {
            let file_name = if attempt == 0 {
                format!("{}_{first_seq}.jsonl", cfg.prefix)
            } else {
                format!("{}_{first_seq}_{attempt}.jsonl", cfg.prefix)
            };
            let path = cfg.dir.join(file_name);
            let mut opts = OpenOptions::new();
            opts.create_new(true).read(true).write(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600);
            }
            match opts.open(&path) {
                Ok(mut file) => {
                    if let Err(err) = file.write_all(header_line.as_bytes()) {
                        drop(file);
                        let _ = std::fs::remove_file(&path);
                        return Err(format!(
                            "failed to write attribution journal header {}: {err}",
                            path.display()
                        ));
                    }
                    return Ok(Self {
                        path,
                        writer: Some(file),
                        reader: None,
                        spilled_count: 0,
                        total_written_frames: 0,
                        remaining_count: None,
                        spilled_bytes: header_len,
                        first_frame_offset: header_len,
                        seek_start_offset: header_len,
                        after_seq_filter: 0,
                        journal_envelope: true,
                        unlink_on_drop: false,
                    });
                }
                Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(err) => {
                    return Err(format!(
                        "failed to create persistent attribution journal {}: {err}",
                        path.display()
                    ));
                }
            }
        }
        Err(format!(
            "failed to allocate deterministic attribution journal in {}",
            cfg.dir.display()
        ))
    }

    fn open_persisted_journal_for_read(path: PathBuf, after_seq: u64) -> Result<Self, String> {
        use std::io::BufRead;
        if !verify_private_regular_file(&path) {
            return Err(format!(
                "persisted attribution journal {} is missing or invalid",
                path.display()
            ));
        }
        let file = std::fs::File::open(&path).map_err(|err| {
            format!(
                "failed to open persisted attribution journal {}: {err}",
                path.display()
            )
        })?;
        let mut reader = std::io::BufReader::new(file);
        let mut line = String::new();
        let mut validated_header: Option<AttributionJournalHeader> = None;
        loop {
            line.clear();
            let n = reader.read_line(&mut line).map_err(|err| {
                format!(
                    "failed to read header of persisted attribution journal {}: {err}",
                    path.display()
                )
            })?;
            if n == 0 {
                break;
            }
            let trimmed = line.trim_end_matches(['\r', '\n']);
            if trimmed.is_empty() {
                continue;
            }
            match serde_json::from_str::<AttributionJournalLine>(trimmed) {
                Ok(AttributionJournalLine::Header(h)) => {
                    if h.version != ATTRIBUTION_JOURNAL_VERSION {
                        return Err(format!(
                            "unsupported attribution journal version {} in {} (expected {ATTRIBUTION_JOURNAL_VERSION})",
                            h.version,
                            path.display()
                        ));
                    }
                    if h.agent_id.trim().is_empty() || h.shim_generation_id.trim().is_empty() {
                        return Err(format!(
                            "attribution journal {} has empty agent_id or shim_generation_id header",
                            path.display()
                        ));
                    }
                    validated_header = Some(h);
                    break;
                }
                _ => {
                    return Err(format!(
                        "persisted attribution journal {} does not start with a valid version-{ATTRIBUTION_JOURNAL_VERSION} header",
                        path.display()
                    ));
                }
            }
        }
        if validated_header.is_none() {
            return Err(format!(
                "persisted attribution journal {} is empty or missing header",
                path.display()
            ));
        }
        Ok(Self {
            path,
            writer: None,
            reader: Some(reader),
            spilled_count: 0,
            total_written_frames: 0,
            remaining_count: None,
            spilled_bytes: 0,
            first_frame_offset: 0,
            seek_start_offset: 0,
            after_seq_filter: after_seq,
            journal_envelope: true,
            unlink_on_drop: false,
        })
    }

    fn append_frame(
        &mut self,
        frame: &orbit_shim::ShimFrame,
        max_spill_bytes: u64,
        cached_in_ram: bool,
    ) -> Result<(), String> {
        use std::io::Write;
        let mut line = if self.journal_envelope {
            serde_json::to_string(&AttributionJournalLine::Frame {
                frame: frame.clone(),
            })
        } else {
            serde_json::to_string(frame)
        }
        .map_err(|err| format!("failed to serialize spilled shim frame: {err}"))?;
        line.push('\n');
        let line_len = line.len() as u64;
        if self.spilled_bytes.saturating_add(line_len) > max_spill_bytes {
            return Err(format!(
                "pending attribution disk spill limit ({max_spill_bytes} bytes) exceeded"
            ));
        }
        let writer = self
            .writer
            .as_mut()
            .ok_or_else(|| "pending attribution spill writer is not open".to_string())?;
        // Write directly to the OS file descriptor (zero userspace BufWriter delay) so an abrupt
        // daemon process exit (`_exit` / `SIGKILL`) NEVER loses already-accepted frames (R27-01).
        writer
            .write_all(line.as_bytes())
            .map_err(|err| format!("failed to write pending attribution spill file: {err}"))?;
        self.total_written_frames += 1;
        self.spilled_bytes = self.spilled_bytes.saturating_add(line_len);
        if cached_in_ram {
            self.seek_start_offset = self.spilled_bytes;
        } else {
            self.spilled_count += 1;
        }
        Ok(())
    }

    fn append_exit_preserved(&mut self, meta: PreservedExitMetadata) -> Result<(), String> {
        use std::io::Write;
        if !self.journal_envelope {
            return Ok(());
        }
        let mut line = serde_json::to_string(&AttributionJournalLine::ExitPreserved(meta))
            .map_err(|err| format!("failed to serialize exit-preserved metadata: {err}"))?;
        line.push('\n');
        if let Some(writer) = self.writer.as_mut() {
            writer
                .write_all(line.as_bytes())
                .map_err(|err| format!("failed to write exit-preserved metadata: {err}"))?;
            let _ = writer.sync_data();
        }
        self.unlink_on_drop = false;
        Ok(())
    }

    fn finish_for_read(&mut self, from_first_frame: bool) -> Result<(), String> {
        use std::io::{Seek, SeekFrom};
        let mut file = self
            .writer
            .take()
            .ok_or_else(|| "pending attribution spill writer already closed".to_string())?;
        let offset = if from_first_frame {
            self.remaining_count = Some(self.total_written_frames);
            self.first_frame_offset
        } else {
            self.remaining_count = Some(self.spilled_count);
            self.seek_start_offset
        };
        file.seek(SeekFrom::Start(offset))
            .map_err(|err| format!("failed to rewind pending attribution spill file: {err}"))?;
        self.reader = Some(std::io::BufReader::new(file));
        Ok(())
    }

    fn is_known_exhausted(&self) -> bool {
        self.remaining_count == Some(0)
    }

    fn read_next_frame(&mut self) -> Result<Option<orbit_shim::ShimFrame>, String> {
        use std::io::BufRead;
        if self.remaining_count == Some(0) {
            return Ok(None);
        }
        let Some(reader) = self.reader.as_mut() else {
            return Ok(None);
        };
        let mut line = String::new();
        loop {
            line.clear();
            let n = reader
                .read_line(&mut line)
                .map_err(|err| format!("failed to read pending attribution spill file: {err}"))?;
            if n == 0 {
                self.remaining_count = Some(0);
                return Ok(None);
            }
            let trimmed = line.trim_end_matches(['\r', '\n']);
            if trimmed.is_empty() {
                continue;
            }
            let frame = if self.journal_envelope {
                match serde_json::from_str::<AttributionJournalLine>(trimmed) {
                    Ok(AttributionJournalLine::Frame { frame }) => frame,
                    Ok(AttributionJournalLine::Header(_))
                    | Ok(AttributionJournalLine::ExitPreserved(_)) => continue,
                    Err(err) => {
                        if self.remaining_count.is_none() {
                            // Cold-reattach streaming recovery: tolerate a torn trailing line from
                            // an abrupt OS crash without aborting earlier complete frames.
                            self.remaining_count = Some(0);
                            return Ok(None);
                        }
                        return Err(format!(
                            "corrupt NDJSON line in pending attribution journal: {err}"
                        ));
                    }
                }
            } else {
                serde_json::from_str::<orbit_shim::ShimFrame>(trimmed).map_err(|err| {
                    format!("corrupt NDJSON line in pending attribution spill file: {err}")
                })?
            };
            if let Some(rem) = self.remaining_count.as_mut() {
                *rem = rem.saturating_sub(1);
            }
            if self.after_seq_filter > 0 && frame.seq().is_some_and(|s| s <= self.after_seq_filter)
            {
                continue;
            }
            return Ok(Some(frame));
        }
    }
}

impl Drop for AttributionSpillFile {
    fn drop(&mut self) {
        self.writer.take();
        self.reader.take();
        if self.unlink_on_drop {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

#[derive(Debug)]
enum ReplaySegment {
    Mem(VecDeque<orbit_shim::ShimFrame>),
    Spill(AttributionSpillFile),
    MergedJournals(Box<AttributionJournalKWayStream>),
}

/// Bounded-RAM FIFO replay queue fed from [`PendingAttributionBuffer`] or persisted cold-reattach
/// attribution journals (R26-01 / R26-02 / R26-03 / R27-01 / R27-02 / R27-04 / R28-01).
/// Keeps strictly at most [`PendingAttributionBuffer::MAX_MEM_FRAMES`] (512) frames resident in
/// memory at once (`mem_len() <= 512`), streams spilled tails and cold-reattach journals
/// line-by-line via O(k)-RAM k-way merge with deduplication and conflict detection, and explicitly
/// returns [`ReplayPopOutcome::Exhausted`] on local EOF so callers never confuse replay completion
/// with shim transport disconnect!
#[derive(Debug, Default)]
pub struct ReplaySpillQueue {
    segments: VecDeque<ReplaySegment>,
}

impl ReplaySpillQueue {
    /// Preloads verified persisted attribution journal files on cold reattach using an O(k)-RAM
    /// ordered k-way merger (`AttributionJournalKWayStream`), streaming frames strictly newer than
    /// `after_seq` (`seq > after_seq`) in strictly ascending, deduplicated, conflict-checked order
    /// with `0` frames loaded upfront into RAM (R27-01 / R28-01 / R28-04).
    pub fn from_persisted_journals(paths: &[PathBuf], after_seq: u64) -> Result<Self, String> {
        let mut queue = Self::default();
        if !paths.is_empty() {
            let stream = AttributionJournalKWayStream::open(paths, after_seq)?;
            queue
                .segments
                .push_back(ReplaySegment::MergedJournals(Box::new(stream)));
        }
        Ok(queue)
    }

    pub fn is_empty(&self) -> bool {
        self.segments.is_empty()
    }

    pub fn mem_len(&self) -> usize {
        self.segments
            .iter()
            .map(|seg| match seg {
                ReplaySegment::Mem(q) => q.len(),
                ReplaySegment::Spill(_) | ReplaySegment::MergedJournals(_) => 0,
            })
            .sum()
    }

    pub fn push_frame(&mut self, frame: orbit_shim::ShimFrame) {
        if let Some(ReplaySegment::Mem(q)) = self.segments.back_mut() {
            q.push_back(frame);
        } else {
            let mut q = VecDeque::with_capacity(1);
            q.push_back(frame);
            self.segments.push_back(ReplaySegment::Mem(q));
        }
    }

    /// Pops the next frame in FIFO order, explicitly returning [`ReplayPopOutcome::Exhausted`]
    /// when local replay finishes (R27-02). Drops exhausted `Spill` segments immediately on their
    /// final frame whenever the spilled frame count is known, eliminating extra EOF loops.
    pub fn pop_next(&mut self) -> Result<ReplayPopOutcome, String> {
        loop {
            let Some(front) = self.segments.front_mut() else {
                return Ok(ReplayPopOutcome::Exhausted);
            };
            match front {
                ReplaySegment::Mem(q) => {
                    if let Some(frame) = q.pop_front() {
                        if q.is_empty() {
                            self.segments.pop_front();
                        }
                        return Ok(ReplayPopOutcome::Frame(frame));
                    }
                    self.segments.pop_front();
                }
                ReplaySegment::Spill(spill) => match spill.read_next_frame() {
                    Ok(Some(frame)) => {
                        if spill.is_known_exhausted() {
                            self.segments.pop_front();
                        }
                        return Ok(ReplayPopOutcome::Frame(frame));
                    }
                    Ok(None) => {
                        self.segments.pop_front();
                    }
                    Err(err) => {
                        self.segments.pop_front();
                        return Err(err);
                    }
                },
                ReplaySegment::MergedJournals(stream) => match stream.next_frame() {
                    Ok(ReplayPopOutcome::Frame(frame)) => {
                        if stream.is_exhausted() {
                            self.segments.pop_front();
                        }
                        return Ok(ReplayPopOutcome::Frame(frame));
                    }
                    Ok(ReplayPopOutcome::Exhausted) => {
                        self.segments.pop_front();
                    }
                    Err(err) => {
                        self.segments.pop_front();
                        return Err(err);
                    }
                },
            }
        }
    }

    pub fn pop_front(&mut self) -> Result<Option<orbit_shim::ShimFrame>, String> {
        match self.pop_next()? {
            ReplayPopOutcome::Frame(frame) => Ok(Some(frame)),
            ReplayPopOutcome::Exhausted => Ok(None),
        }
    }

    pub fn clear(&mut self) {
        self.segments.clear();
    }
}

/// Bounded-RAM fail-closed FIFO buffer of shim frames (`StdoutLine`, `StderrLine`, matching RPC
/// responses, etc.) received while turn attribution is `Unknown` (R25-01 / R26-01 / R26-02 /
/// R26-03 / R27-01 / R27-03 / R27-04).
/// - Retains strictly at most `MAX_MEM_FRAMES` (512) frames in RAM (`mem_len() <= 512`), both
///   during buffering and across `drain_into_replay` handoff (`R27-04`).
/// - In production (`for_session_config`), persists EVERY unconfirmed frame starting from Frame #1
///   to a deterministic `0600` journal keyed by `(agent_id, shim_generation_id)` so an abrupt OS
///   daemon exit NEVER loses leading frames after the shim's 256-frame ring wraps (`R27-01`), and
///   clean child exit while `Unknown` preserves frames + RPC identity on disk (`R27-03`).
/// - Exposes [`Self::oldest_seq`] so callers strictly freeze continuous SQLite cursor commits below
///   the earliest unattributed frame across `stderr` and all subsequent sequenced frames.
/// - Any disk spill I/O failure or disk cap violation returns `Err(...)` so callers fail closed
///   without advancing `confirmed_shim_cursor` or publishing truncated final messages.
#[derive(Debug)]
pub struct PendingAttributionBuffer {
    spill_dir: PathBuf,
    journal_cfg: Option<AttributionJournalConfig>,
    max_mem_frames: usize,
    max_spill_bytes: u64,
    frames: VecDeque<orbit_shim::ShimFrame>,
    spill: Option<AttributionSpillFile>,
    oldest_seq: Option<u64>,
    latest_seq: Option<u64>,
    last_unknown_check: Option<std::time::Instant>,
}

impl Default for PendingAttributionBuffer {
    fn default() -> Self {
        Self::with_limits(
            std::env::temp_dir(),
            Self::MAX_MEM_FRAMES,
            Self::DEFAULT_MAX_SPILL_BYTES,
        )
    }
}

impl PendingAttributionBuffer {
    pub const MAX_MEM_FRAMES: usize = 512;
    pub const DEFAULT_MAX_SPILL_BYTES: u64 = 64 * 1024 * 1024;
    const UNKNOWN_REQUERY_MIN_INTERVAL: std::time::Duration = std::time::Duration::from_millis(25);

    /// Constructs a production buffer backed by a deterministic cross-process attribution journal
    /// keyed by `(agent_id, shim_generation_id)` whenever configured by `orbit-daemon`, falling
    /// back cleanly to a socket-adjacent spill buffer in standalone provider unit tests (R27-01 /
    /// R27-03).
    pub fn for_session_config(
        cfg: &SessionLaunchConfig,
        shim: &orbit_shim::ShimClient,
        is_reattached: bool,
    ) -> Self {
        let use_fallback_fresh = !is_reattached
            && cfg.reattach_existing_shim
            && cfg
                .persisted_reattach_state
                .fallback_fresh_shim_generation_id
                .is_some();
        let (sgen, prefix_opt) = if use_fallback_fresh {
            (
                cfg.persisted_reattach_state
                    .fallback_fresh_shim_generation_id
                    .clone()
                    .unwrap_or_default(),
                cfg.persisted_reattach_state
                    .fallback_fresh_attribution_journal_prefix
                    .clone(),
            )
        } else {
            (
                cfg.persisted_reattach_state.shim_generation_id.clone(),
                cfg.persisted_reattach_state
                    .attribution_journal_prefix
                    .clone(),
            )
        };
        if let (Some(dir), Some(prefix)) = (
            cfg.persisted_reattach_state.attribution_journal_dir.clone(),
            prefix_opt,
        ) && !prefix.trim().is_empty()
            && !sgen.trim().is_empty()
        {
            return Self::with_persistent_journal(
                AttributionJournalConfig {
                    dir,
                    prefix,
                    agent_id: cfg.agent_id.clone(),
                    shim_generation_id: sgen,
                    shim_instance_id: shim.shim_instance_id().map(ToOwned::to_owned),
                    exit_ledger_path: shim.exit_ledger_path().map(ToOwned::to_owned),
                },
                Self::MAX_MEM_FRAMES,
                Self::DEFAULT_MAX_SPILL_BYTES,
            );
        }
        Self::for_shim_socket(&cfg.shim_socket)
    }

    /// Constructs a buffer whose temporary disk spill (only created if > 512 frames accumulate)
    /// lives alongside `shim_socket` (falling back to `std::env::temp_dir()` if the parent dir is
    /// unavailable).
    pub fn for_shim_socket(shim_socket: &std::path::Path) -> Self {
        let dir = shim_socket
            .parent()
            .filter(|p| p.is_dir())
            .map(std::path::Path::to_path_buf)
            .unwrap_or_else(std::env::temp_dir);
        Self::with_limits(dir, Self::MAX_MEM_FRAMES, Self::DEFAULT_MAX_SPILL_BYTES)
    }

    pub fn with_persistent_journal(
        journal_cfg: AttributionJournalConfig,
        max_mem_frames: usize,
        max_spill_bytes: u64,
    ) -> Self {
        Self {
            spill_dir: journal_cfg.dir.clone(),
            journal_cfg: Some(journal_cfg),
            max_mem_frames: max_mem_frames.max(1),
            max_spill_bytes,
            frames: VecDeque::new(),
            spill: None,
            oldest_seq: None,
            latest_seq: None,
            last_unknown_check: None,
        }
    }

    pub fn with_limits(spill_dir: PathBuf, max_mem_frames: usize, max_spill_bytes: u64) -> Self {
        Self {
            spill_dir,
            journal_cfg: None,
            max_mem_frames: max_mem_frames.max(1),
            max_spill_bytes,
            frames: VecDeque::new(),
            spill: None,
            oldest_seq: None,
            latest_seq: None,
            last_unknown_check: None,
        }
    }

    pub fn note_unknown_check_now(&mut self) {
        self.last_unknown_check = Some(std::time::Instant::now());
    }

    pub fn recently_checked_unknown(&self) -> bool {
        self.last_unknown_check
            .is_some_and(|t| t.elapsed() < Self::UNKNOWN_REQUERY_MIN_INTERVAL)
    }

    pub fn is_empty(&self) -> bool {
        self.frames.is_empty() && self.spill.is_none()
    }

    pub fn mem_len(&self) -> usize {
        self.frames.len()
    }

    pub fn spilled_len(&self) -> usize {
        self.spill.as_ref().map_or(0, |s| s.spilled_count)
    }

    pub fn total_len(&self) -> usize {
        self.mem_len().saturating_add(self.spilled_len())
    }

    pub fn oldest_seq(&self) -> Option<u64> {
        self.oldest_seq
    }

    pub fn latest_seq(&self) -> Option<u64> {
        self.latest_seq
    }

    pub fn spill_path(&self) -> Option<&std::path::Path> {
        self.spill.as_ref().map(|s| s.path.as_path())
    }

    /// Appends `frame` in strict FIFO order without ever discarding buffered frames.
    /// - Keeps strictly at most `max_mem_frames` (512) frames resident in RAM.
    /// - When a deterministic persistent journal is configured (`R27-01` / `R27-03`), writes and
    ///   flushes EVERY frame from Frame #1 to the OS file descriptor so sudden OS process exit or
    ///   clean child exit never loses leading frames.
    pub fn push_frame(&mut self, frame: orbit_shim::ShimFrame) -> Result<(), String> {
        let was_empty = self.is_empty();
        let seq = frame.seq();
        if let Some(ref jcfg) = self.journal_cfg {
            let can_cache_in_ram = self.frames.len() < self.max_mem_frames
                && self.spill.as_ref().is_none_or(|s| s.spilled_count == 0);
            if self.spill.is_none() {
                self.spill = Some(AttributionSpillFile::create_persistent_journal(
                    jcfg,
                    seq.unwrap_or(0),
                    self.max_spill_bytes,
                )?);
            }
            if let Some(spill) = self.spill.as_mut() {
                spill.append_frame(&frame, self.max_spill_bytes, can_cache_in_ram)?;
            }
            if can_cache_in_ram {
                self.frames.push_back(frame);
            }
        } else if self.spill.is_none() && self.frames.len() < self.max_mem_frames {
            self.frames.push_back(frame);
        } else {
            if self.spill.is_none() {
                self.spill = Some(AttributionSpillFile::create_temp_in(&self.spill_dir)?);
            }
            if let Some(spill) = self.spill.as_mut() {
                spill.append_frame(&frame, self.max_spill_bytes, false)?;
            }
        }
        if let Some(s) = seq {
            self.oldest_seq = Some(match self.oldest_seq {
                Some(cur) => cur.min(s),
                None => s,
            });
            self.latest_seq = Some(match self.latest_seq {
                Some(cur) => cur.max(s),
                None => s,
            });
        }
        if was_empty {
            self.note_unknown_check_now();
        }
        Ok(())
    }

    /// Convenience wrapper for deferring a raw `ShimFrame::StdoutLine`.
    pub fn push_stdout(&mut self, seq: Option<u64>, line: String) -> Result<(), String> {
        self.push_frame(orbit_shim::ShimFrame::StdoutLine { line, seq })
    }

    /// Durably preserves all pending frames + `UncertainPromptTracker` bindings on disk when the
    /// peer exits cleanly or the shim UDS closes while attribution is still `Unknown` (R27-03).
    /// Never deletes the persisted journal file on `Drop`!
    pub fn preserve_on_exit(&mut self, uncertain: &UncertainPromptTracker, exit_code: Option<i32>) {
        if self.is_empty() {
            return;
        }
        if let Some(spill) = self.spill.as_mut() {
            let meta = PreservedExitMetadata {
                exit_code,
                uncertain_prompts: uncertain.snapshot_entries(),
                oldest_seq: self.oldest_seq,
                latest_seq: self.latest_seq,
            };
            let _ = spill.append_exit_preserved(meta);
            spill.unlink_on_drop = false;
        }
        self.frames.clear();
        self.spill = None;
        self.oldest_seq = None;
        self.latest_seq = None;
        self.last_unknown_check = None;
    }

    /// Transfers all buffered frames (in-memory head + optional ordered disk spill tail) plus an
    /// optional `trailing` frame into `replay` while strictly preserving exact FIFO order AND the
    /// hard `replay.mem_len() <= max_mem_frames` (512) RAM budget (R27-04)!
    pub fn drain_into_replay(
        &mut self,
        replay: &mut ReplaySpillQueue,
        trailing: Option<orbit_shim::ShimFrame>,
    ) -> Result<(), String> {
        // R27-04: Account for `trailing` under the SAME `max_mem_frames` (512) budget BEFORE
        // moving `self.frames` + `self.spill` into `replay`, so `512 + tail` and `513 + tail`
        // NEVER push `replay.mem_len()` to 513!
        if let Some(frame) = trailing {
            self.push_frame(frame)?;
        }

        let mut mem = std::mem::take(&mut self.frames);
        let spill_opt = self.spill.take();
        self.oldest_seq = None;
        self.latest_seq = None;
        self.last_unknown_check = None;

        let avail_ram = self.max_mem_frames.saturating_sub(replay.mem_len());
        if let Some(mut spill) = spill_opt {
            if spill.journal_envelope {
                if mem.len() <= avail_ram {
                    if !mem.is_empty() {
                        replay.segments.push_back(ReplaySegment::Mem(mem));
                    }
                    if spill.spilled_count > 0 {
                        spill.finish_for_read(false)?;
                        replay.segments.push_back(ReplaySegment::Spill(spill));
                    }
                } else {
                    // `replay` already holds resident frames; stream the entire journal from frame #1
                    // directly off disk with 0 extra RAM!
                    drop(mem);
                    spill.finish_for_read(true)?;
                    replay.segments.push_back(ReplaySegment::Spill(spill));
                }
            } else {
                if mem.len() <= avail_ram {
                    if !mem.is_empty() {
                        replay.segments.push_back(ReplaySegment::Mem(mem));
                    }
                    if spill.spilled_count > 0 {
                        spill.finish_for_read(false)?;
                        replay.segments.push_back(ReplaySegment::Spill(spill));
                    }
                } else {
                    // Keep exact `avail_ram` prefix in RAM and spill the remainder before `spill`.
                    let keep_mem: VecDeque<orbit_shim::ShimFrame> =
                        mem.drain(..avail_ram).collect();
                    if !keep_mem.is_empty() {
                        replay.segments.push_back(ReplaySegment::Mem(keep_mem));
                    }
                    if !mem.is_empty() {
                        let mut mid_spill = AttributionSpillFile::create_temp_in(&self.spill_dir)?;
                        for f in mem {
                            mid_spill.append_frame(&f, self.max_spill_bytes, false)?;
                        }
                        mid_spill.finish_for_read(false)?;
                        replay.segments.push_back(ReplaySegment::Spill(mid_spill));
                    }
                    if spill.spilled_count > 0 {
                        spill.finish_for_read(false)?;
                        replay.segments.push_back(ReplaySegment::Spill(spill));
                    }
                }
            }
        } else if !mem.is_empty() {
            if mem.len() <= avail_ram {
                replay.segments.push_back(ReplaySegment::Mem(mem));
            } else {
                let keep_mem: VecDeque<orbit_shim::ShimFrame> = mem.drain(..avail_ram).collect();
                if !keep_mem.is_empty() {
                    replay.segments.push_back(ReplaySegment::Mem(keep_mem));
                }
                if !mem.is_empty() {
                    let mut extra_spill = AttributionSpillFile::create_temp_in(&self.spill_dir)?;
                    for f in mem {
                        extra_spill.append_frame(&f, self.max_spill_bytes, false)?;
                    }
                    extra_spill.finish_for_read(false)?;
                    replay.segments.push_back(ReplaySegment::Spill(extra_spill));
                }
            }
        }
        Ok(())
    }

    pub fn clear(&mut self) {
        self.frames.clear();
        self.spill = None;
        self.oldest_seq = None;
        self.latest_seq = None;
        self.last_unknown_check = None;
    }
}

/// Outcome of re-checking a non-empty [`PendingAttributionBuffer`] against the surviving shim
/// ledger when a new frame arrives or the 250ms wake timer fires (R25-01).
#[derive(Debug, Clone)]
pub enum PendingBufferCheck {
    /// Ledger is still `Unknown`; keep deferring frames fail-closed without mutating prior turn A
    /// or advancing `confirmed_shim_cursor`.
    StillUnknownDefer,
    /// Ledger resolved (`Delivered`, `InFlight`, or `Failed` purged); drain buffered frames (and
    /// any newly arrived frame) through `ready_replay_frames` in exact FIFO order.
    FlushAndReplay {
        /// Set ONLY when `Delivered` had no `dispatched_after_seq` boundary so the front uncertain
        /// prompt must be promoted before replaying buffered frames.
        promote_without_seq: Option<UncertainPromptDispatch>,
    },
}

/// Burst-coalesced variant of [`check_pending_attribution_buffer`] used on incoming frames while
/// [`PendingAttributionBuffer`] is non-empty (R26-03): skips redundant UDS `QueryWriteStatus`
/// round-trips within 25 ms of an `Unknown` response so 600–2,000+ frame bursts ingest into
/// RAM + disk spill in milliseconds instead of performing one synchronous query per chunk, while
/// `ConfirmUncertainPrompt`, the 250 ms wake timer, and any frame arriving >= 25 ms later always
/// re-query immediately.
pub async fn check_pending_attribution_buffer_throttled(
    uncertain_prompts: &mut UncertainPromptTracker,
    pending_buf: &mut PendingAttributionBuffer,
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
) -> PendingBufferCheck {
    if pending_buf.recently_checked_unknown()
        && uncertain_prompts.front_confirmed_after_seq().is_none()
    {
        return PendingBufferCheck::StillUnknownDefer;
    }
    let outcome = check_pending_attribution_buffer(uncertain_prompts, shim_socket, shim).await;
    if matches!(outcome, PendingBufferCheck::StillUnknownDefer) {
        pending_buf.note_unknown_check_now();
    }
    outcome
}

/// Evaluates whether a non-empty [`PendingAttributionBuffer`] can now be flushed and replayed in
/// exact FIFO order against the surviving shim's write ledger (R25-01).
pub async fn check_pending_attribution_buffer(
    uncertain_prompts: &mut UncertainPromptTracker,
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
) -> PendingBufferCheck {
    loop {
        let Some((front_tid, front_mid)) = uncertain_prompts
            .peek_front_new_turn()
            .map(|u| (u.turn_id.clone(), u.message_id.clone()))
        else {
            return PendingBufferCheck::FlushAndReplay {
                promote_without_seq: None,
            };
        };
        if uncertain_prompts.front_confirmed_after_seq().is_some() {
            return PendingBufferCheck::FlushAndReplay {
                promote_without_seq: None,
            };
        }
        let state =
            query_uncertain_prompt_ledger_state(shim_socket, shim, front_mid.as_deref()).await;
        match state {
            UncertainPromptLedgerState::Unknown => return PendingBufferCheck::StillUnknownDefer,
            UncertainPromptLedgerState::Failed(_) => {
                let _ = uncertain_prompts.take_front_new_turn();
                continue;
            }
            UncertainPromptLedgerState::InFlight => {
                return PendingBufferCheck::FlushAndReplay {
                    promote_without_seq: None,
                };
            }
            UncertainPromptLedgerState::Delivered {
                dispatched_after_seq: Some(dseq),
            } => {
                uncertain_prompts.mark_confirmed_delivered(
                    &front_tid,
                    front_mid.as_deref().unwrap_or(""),
                    dseq,
                );
                return PendingBufferCheck::FlushAndReplay {
                    promote_without_seq: None,
                };
            }
            UncertainPromptLedgerState::Delivered {
                dispatched_after_seq: None,
            } => {
                let u = uncertain_prompts.take_front_new_turn();
                return PendingBufferCheck::FlushAndReplay {
                    promote_without_seq: u,
                };
            }
        }
    }
}

/// Outcome of `DriverCommand::ConfirmUncertainPrompt` when honoring the exact
/// `dispatched_after_seq` frame boundary (R25-02).
#[derive(Debug, Clone)]
pub enum ConfirmUncertainOutcome {
    /// Entry was not present in `UncertainPromptTracker` (already promoted or never uncertain).
    NotFound,
    /// All pre-D frames `<= dispatched_after_seq` have already been consumed -> promote D now.
    PromoteNow(UncertainPromptDispatch),
    /// Pre-D frames `<= dispatched_after_seq` have NOT yet been consumed (`last_seen_frame_seq < dseq`):
    /// keep D in `UncertainPromptTracker` tagged with `confirmed_after_seq = dseq` so frames
    /// `<= dseq` continue attributing to prior turn A and frames `> dseq` promote D.
    DeferUntilAfterSeq(u64),
}

/// Authoritative shim-ledger status for a timed-out (`WriteAckTimedOut`) prompt in
/// [`UncertainPromptTracker`] (R24-01 / R24-02 / R25-01).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UncertainPromptLedgerState {
    /// Surviving shim confirmed `child_stdin.write_all + flush` completed with frame boundary
    /// `dispatched_after_seq`.
    Delivered { dispatched_after_seq: Option<u64> },
    /// Surviving shim reports the prompt write is still blocked/queued in `child_stdin`.
    InFlight,
    /// Surviving shim confirmed the prompt write failed (e.g. `BrokenPipe`); peer never received it.
    Failed(String),
    /// Ledger could not be queried authoritatively (pre-R22 shim or transient socket error).
    Unknown,
}

/// Queries the surviving shim's non-blocking `WriteIdempotencyLedger` for `message_id` (R24-01 /
/// R24-02 / R25-01). Prefers in-band queries over the ALREADY-ATTACHED live `ShimClient` UDS so
/// temporarily moving/unlinking the socket file on disk NEVER breaks ledger attribution!
pub async fn query_uncertain_prompt_ledger_state(
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
    message_id: Option<&str>,
) -> UncertainPromptLedgerState {
    let Some(mid) = message_id.map(str::trim).filter(|s| !s.is_empty()) else {
        return UncertainPromptLedgerState::Unknown;
    };
    if !shim.supports_write_idempotency() {
        return UncertainPromptLedgerState::Unknown;
    }
    let key = mid.to_string();
    let res_opt = match shim
        .query_write_status_in_band(
            std::slice::from_ref(&key),
            std::time::Duration::from_millis(500),
        )
        .await
    {
        Ok(res) if res.supported => Some(res),
        _ => {
            if shim_socket.exists() {
                orbit_shim::ShimClient::query_write_status(shim_socket, std::slice::from_ref(&key))
                    .await
                    .ok()
                    .filter(|r| r.supported)
            } else {
                None
            }
        }
    };
    let Some(res) = res_opt else {
        return UncertainPromptLedgerState::Unknown;
    };
    match res
        .entries
        .into_iter()
        .find(|e| e.idempotency_key == key)
        .map(|e| e.status)
    {
        Some(orbit_shim::ShimWriteStatus::Delivered {
            dispatched_after_seq,
            ..
        }) => UncertainPromptLedgerState::Delivered {
            dispatched_after_seq,
        },
        Some(orbit_shim::ShimWriteStatus::InFlight { .. }) => UncertainPromptLedgerState::InFlight,
        Some(orbit_shim::ShimWriteStatus::Failed { error }) => {
            UncertainPromptLedgerState::Failed(error)
        }
        Some(orbit_shim::ShimWriteStatus::Unknown | orbit_shim::ShimWriteStatus::NotDelivered)
        | None => UncertainPromptLedgerState::Unknown,
    }
}

/// Resolves the front uncertain prompt against the surviving shim's authoritative write ledger
/// before handling a frame WITHOUT an explicit provider RPC ID (R24-02 / R25-01 / R25-02). Purges
/// any confirmed `Failed` entries, respects any cached `confirmed_after_seq` boundary, promotes
/// strictly when `frame_seq > dispatched_after_seq`, and returns `DeferAttribution` when status is
/// `Unknown` so callers hold the frame fail-closed without mutating prior turn A or advancing
/// `confirmed_shim_cursor`.
pub async fn resolve_uncertain_prompt_for_frame(
    uncertain_prompts: &mut UncertainPromptTracker,
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
    frame_seq: Option<u64>,
) -> UncertainFrameResolution {
    loop {
        let Some(front) = uncertain_prompts.peek_front_new_turn() else {
            return UncertainFrameResolution::AttributeToPriorTurn;
        };
        if let Some(dseq) = uncertain_prompts.front_confirmed_after_seq() {
            if frame_seq.is_some_and(|fseq| fseq <= dseq) {
                return UncertainFrameResolution::AttributeToPriorTurn;
            }
            return match uncertain_prompts.take_front_new_turn() {
                Some(u) => UncertainFrameResolution::Promote(u),
                None => UncertainFrameResolution::AttributeToPriorTurn,
            };
        }
        let front_mid = front.message_id.clone();
        let state =
            query_uncertain_prompt_ledger_state(shim_socket, shim, front_mid.as_deref()).await;
        if matches!(state, UncertainPromptLedgerState::Failed(_)) {
            let _ = uncertain_prompts.take_front_new_turn();
            continue;
        }
        return uncertain_prompts.try_resolve_front_new_turn_for_frame(&state, frame_seq);
    }
}

/// Resolves `DriverCommand::ConfirmUncertainPrompt` while strictly respecting the
/// `dispatched_after_seq` frame boundary (R25-02): if `last_seen_frame_seq < dispatched_after_seq`,
/// records the confirmed boundary on `uncertain_prompts` WITHOUT prematurely switching `active_turn_id`
/// so delayed pre-D frames (`<= dispatched_after_seq`) still attribute to prior turn A!
#[allow(clippy::too_many_arguments)]
pub async fn resolve_confirm_uncertain_prompt(
    uncertain_prompts: &mut UncertainPromptTracker,
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
    turn_id: &str,
    message_id: &str,
    dispatched_after_seq: Option<u64>,
    last_seen_frame_seq: u64,
) -> ConfirmUncertainOutcome {
    let Some((entry_tid, entry_mid, is_mid_turn_inject)) = uncertain_prompts
        .peek_by_turn_or_message_id(turn_id, message_id)
        .map(|u| {
            (
                u.turn_id.clone(),
                u.message_id.clone(),
                u.is_mid_turn_inject,
            )
        })
    else {
        return ConfirmUncertainOutcome::NotFound;
    };
    if is_mid_turn_inject {
        return match uncertain_prompts.take_by_turn_or_message_id(turn_id, message_id) {
            Some(u) => ConfirmUncertainOutcome::PromoteNow(u),
            None => ConfirmUncertainOutcome::NotFound,
        };
    }
    let effective_after_seq = match dispatched_after_seq
        .or_else(|| uncertain_prompts.confirmed_after_seq_for(&entry_tid))
    {
        Some(seq) => Some(seq),
        None => {
            match query_uncertain_prompt_ledger_state(
                shim_socket,
                shim,
                entry_mid.as_deref().or(Some(message_id)),
            )
            .await
            {
                UncertainPromptLedgerState::Delivered {
                    dispatched_after_seq: queried_seq,
                } => queried_seq,
                _ => None,
            }
        }
    };
    if let Some(dseq) = effective_after_seq
        && last_seen_frame_seq < dseq
    {
        uncertain_prompts.mark_confirmed_delivered(&entry_tid, message_id, dseq);
        return ConfirmUncertainOutcome::DeferUntilAfterSeq(dseq);
    }
    match uncertain_prompts.take_by_turn_or_message_id(turn_id, message_id) {
        Some(u) => ConfirmUncertainOutcome::PromoteNow(u),
        None => ConfirmUncertainOutcome::NotFound,
    }
}

/// Resolution outcome when a new prompt `E` (distinct `message_id`) arrives while
/// [`UncertainPromptTracker`] holds an unresolved prompt `D` (R24-01).
#[derive(Debug, Clone)]
pub enum UncertainPreSendResolution {
    /// All prior uncertain entries were confirmed `Failed` and purged (or none existed); `E` may
    /// proceed normally on the idle path.
    Clear,
    /// Front uncertain prompt `D` was confirmed `Delivered` on `child_stdin` -> promote `D` to the
    /// active turn and queue `E` strictly behind `D`.
    PromoteDeliveredAndQueue(UncertainPromptDispatch),
    /// Front uncertain prompt `D` is still `InFlight` (or `Unknown`) -> keep `D` in
    /// `UncertainPromptTracker` and queue `E` strictly behind `D` without writing `E` to stdin!
    StillInFlightQueueBehind { blocking_turn_id: String },
}

/// Resolves any front uncertain prompt `D` against the surviving shim's authoritative write ledger
/// when a DIFFERENT prompt `E` arrives (or when the queued-behind-uncertain wake timer fires)
/// (R24-01 / R24-02 / R25-02).
///
/// Only eagerly promotes `D` when `D` is `Delivered` AND every pre-D frame has already been
/// consumed (`dispatched_after_seq.is_none_or(|dseq| last_seen_frame_seq >= dseq)`); if earlier
/// frames `<= dispatched_after_seq` are still unread in `shim.rx`, keeps `D` pending and queues
/// `E` behind `D` so those unread frames stay strictly attributed to the prior turn A!
pub async fn resolve_uncertain_prompt_for_new_send(
    uncertain_prompts: &mut UncertainPromptTracker,
    shim_socket: &std::path::Path,
    shim: &orbit_shim::ShimClient,
    last_seen_frame_seq: u64,
) -> UncertainPreSendResolution {
    loop {
        let Some((front_tid, front_mid)) = uncertain_prompts
            .peek_front_new_turn()
            .map(|u| (u.turn_id.clone(), u.message_id.clone()))
        else {
            return UncertainPreSendResolution::Clear;
        };
        if let Some(dseq) = uncertain_prompts.front_confirmed_after_seq() {
            if last_seen_frame_seq < dseq {
                return UncertainPreSendResolution::StillInFlightQueueBehind {
                    blocking_turn_id: front_tid,
                };
            }
            if let Some(u) = uncertain_prompts.take_front_new_turn() {
                return UncertainPreSendResolution::PromoteDeliveredAndQueue(u);
            }
            return UncertainPreSendResolution::Clear;
        }
        let state =
            query_uncertain_prompt_ledger_state(shim_socket, shim, front_mid.as_deref()).await;
        match state {
            UncertainPromptLedgerState::Failed(_) => {
                let _ = uncertain_prompts.take_front_new_turn();
                continue;
            }
            UncertainPromptLedgerState::Delivered {
                dispatched_after_seq,
            } => {
                if let Some(dseq) = dispatched_after_seq
                    && last_seen_frame_seq < dseq
                {
                    uncertain_prompts.mark_confirmed_delivered(
                        &front_tid,
                        front_mid.as_deref().unwrap_or(""),
                        dseq,
                    );
                    return UncertainPreSendResolution::StillInFlightQueueBehind {
                        blocking_turn_id: front_tid,
                    };
                }
                if let Some(u) = uncertain_prompts.take_front_new_turn() {
                    return UncertainPreSendResolution::PromoteDeliveredAndQueue(u);
                }
                return UncertainPreSendResolution::Clear;
            }
            UncertainPromptLedgerState::InFlight | UncertainPromptLedgerState::Unknown => {
                return UncertainPreSendResolution::StillInFlightQueueBehind {
                    blocking_turn_id: front_tid,
                };
            }
        }
    }
}

const PROMPT_DISPATCH_STATE_PENDING: u8 = 0;
const PROMPT_DISPATCH_STATE_DISPATCHING: u8 = 1;
const PROMPT_DISPATCH_STATE_CANCELLED: u8 = 2;

/// Atomically cancels a queued `DriverCommand::SendPrompt` receipt if the driver has NOT yet
/// begun dispatching it (`Pending -> Cancelled`). Returns `true` iff cancellation succeeded, in
/// which case the driver is guaranteed to skip the command with 0 bytes written to `shim.stdin`.
pub fn cancel_prompt_receipt_if_pending(flag: &std::sync::atomic::AtomicU8) -> bool {
    flag.compare_exchange(
        PROMPT_DISPATCH_STATE_PENDING,
        PROMPT_DISPATCH_STATE_CANCELLED,
        std::sync::atomic::Ordering::AcqRel,
        std::sync::atomic::Ordering::Acquire,
    )
    .is_ok()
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

/// One-shot receipt embedded in `DriverCommand::SendPrompt` so the actual receiver loop
/// confirms dequeuing the command by stable `message_id` and inserts an in-stream
/// `DriverEvent::TurnActivated` FIFO barrier onto `evt_tx` strictly after all prior-turn events
/// and strictly before any new-turn events (R9-01 / R10-01 / R11-01 / R12-02).
///
/// Holds only a `WeakSender<DriverEvent>` so neither `LiveAgentEntry` nor an unread queued
/// `SendPrompt` ever prevents `evt_rx` from observing EOF when the provider actor exits (R12-02).
#[derive(Clone, Default)]
pub struct PromptDeliveryReceipt {
    tx: std::sync::Arc<std::sync::Mutex<Option<tokio::sync::oneshot::Sender<Option<String>>>>>,
    acked: std::sync::Arc<std::sync::atomic::AtomicBool>,
    /// Atomic pre-dequeue cancellation gate (`0 = Pending`, `1 = Dispatching`, `2 = Cancelled`),
    /// mirroring `ControlCommandReceipt` (`R36-01`): if a caller times out before the driver
    /// dequeues `SendPrompt`, the caller transitions `Pending -> Cancelled` so the driver skips
    /// the stale command with 0 bytes written to `shim.stdin`.
    dispatch_state: std::sync::Arc<std::sync::atomic::AtomicU8>,
    turn_barrier: Option<(String, Option<String>, mpsc::WeakSender<DriverEvent>)>,
    barrier_emitted: std::sync::Arc<std::sync::atomic::AtomicBool>,
    /// Non-zero (`DeferredPromptPriority::as_u8()`) ONLY when the driver accepted this prompt
    /// into an internal in-memory queue (`pending_interrupt_replacement`, `pending_human_steers`,
    /// or `pending_prompts`) without yet delivering it to the upstream peer (R15-01).
    deferred_priority: std::sync::Arc<std::sync::atomic::AtomicU8>,
    /// Explicit rejection `(error_message, confirmed_unsent)` populated when child-pipe write
    /// confirmation fails (`BrokenPipe` / `child_stdin_broken` -> `confirmed_unsent = true`,
    /// `WriteAckTimedOut` -> `confirmed_unsent = false`) (R22-01 / R22-03).
    rejected: std::sync::Arc<std::sync::Mutex<Option<(String, bool)>>>,
}

impl std::fmt::Debug for PromptDeliveryReceipt {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PromptDeliveryReceipt")
            .field(
                "acked",
                &self.acked.load(std::sync::atomic::Ordering::Acquire),
            )
            .field(
                "barrier_emitted",
                &self
                    .barrier_emitted
                    .load(std::sync::atomic::Ordering::Acquire),
            )
            .field(
                "deferred_priority",
                &self
                    .deferred_priority
                    .load(std::sync::atomic::Ordering::Acquire),
            )
            .finish()
    }
}

impl PromptDeliveryReceipt {
    /// Creates a `(receipt, rx)` pair without an attached event-stream barrier. Moving `receipt`
    /// into `DriverCommand::SendPrompt` without retaining any extra clone of `receipt` (callers
    /// may retain `acked_flag()` without retaining `tx`) guarantees that if the receiver drops
    /// before acknowledging, `rx` resolves immediately with `Err(RecvError)`.
    pub fn pair() -> (Self, tokio::sync::oneshot::Receiver<Option<String>>) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        (
            Self {
                tx: std::sync::Arc::new(std::sync::Mutex::new(Some(tx))),
                acked: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
                dispatch_state: std::sync::Arc::new(std::sync::atomic::AtomicU8::new(
                    PROMPT_DISPATCH_STATE_PENDING,
                )),
                turn_barrier: None,
                barrier_emitted: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
                deferred_priority: std::sync::Arc::new(std::sync::atomic::AtomicU8::new(0)),
                rejected: std::sync::Arc::new(std::sync::Mutex::new(None)),
            },
            rx,
        )
    }

    /// Creates a `(receipt, rx)` pair bound weakly to the session's ordered `evt_tx` stream so
    /// acknowledging delivery automatically enqueues `DriverEvent::TurnActivated { turn_id,
    /// message_id }` into the SAME FIFO stream strictly after any prior-turn events still
    /// buffered in `evt_tx` and strictly before any events emitted for the new turn, without
    /// extending the lifetime of `evt_tx` past provider exit (R11-01 / R12-02).
    pub fn pair_with_event_stream(
        turn_id: String,
        message_id: Option<String>,
        evt_tx: mpsc::WeakSender<DriverEvent>,
    ) -> (Self, tokio::sync::oneshot::Receiver<Option<String>>) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        (
            Self {
                tx: std::sync::Arc::new(std::sync::Mutex::new(Some(tx))),
                acked: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
                dispatch_state: std::sync::Arc::new(std::sync::atomic::AtomicU8::new(
                    PROMPT_DISPATCH_STATE_PENDING,
                )),
                turn_barrier: Some((turn_id, message_id, evt_tx)),
                barrier_emitted: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
                deferred_priority: std::sync::Arc::new(std::sync::atomic::AtomicU8::new(0)),
                rejected: std::sync::Arc::new(std::sync::Mutex::new(None)),
            },
            rx,
        )
    }

    /// Returns a cloned handle to the release-acquire acknowledgment flag without cloning the
    /// underlying `oneshot::Sender`, so callers can test `Acquire` happens-before visibility while
    /// preserving immediate channel-drop detection (R10-01).
    pub fn acked_flag(&self) -> std::sync::Arc<std::sync::atomic::AtomicBool> {
        std::sync::Arc::clone(&self.acked)
    }

    /// Returns a cloned handle to the atomic pre-dequeue dispatch state (`Pending` / `Dispatching`
    /// / `Cancelled`) without cloning `oneshot::Sender`.
    pub fn dispatch_state_flag(&self) -> std::sync::Arc<std::sync::atomic::AtomicU8> {
        std::sync::Arc::clone(&self.dispatch_state)
    }

    /// Atomically transitions `Pending -> Dispatching`. Returns `false` if the caller already
    /// timed out and cancelled this queued prompt before the driver dequeued it, in which case the
    /// driver MUST skip it with 0 bytes written to `shim.stdin`.
    pub fn try_begin_dispatch(&self) -> bool {
        self.dispatch_state
            .compare_exchange(
                PROMPT_DISPATCH_STATE_PENDING,
                PROMPT_DISPATCH_STATE_DISPATCHING,
                std::sync::atomic::Ordering::AcqRel,
                std::sync::atomic::Ordering::Acquire,
            )
            .is_ok()
    }

    /// Returns a cloned handle to the `TurnActivated` barrier-emitted flag without cloning
    /// `oneshot::Sender` (R11-01).
    pub fn barrier_emitted_flag(&self) -> std::sync::Arc<std::sync::atomic::AtomicBool> {
        std::sync::Arc::clone(&self.barrier_emitted)
    }

    /// Returns a cloned handle to the driver-deferred priority flag (`0` = not deferred;
    /// `DeferredPromptPriority::as_u8()` = deferred in driver queue awaiting peer delivery)
    /// without cloning `oneshot::Sender` (R15-01).
    pub fn deferred_priority_flag(&self) -> std::sync::Arc<std::sync::atomic::AtomicU8> {
        std::sync::Arc::clone(&self.deferred_priority)
    }

    /// Returns a cloned handle to the explicit write-rejection slot `(error, confirmed_unsent)`
    /// without cloning `oneshot::Sender` (R22-01 / R22-03).
    pub fn rejected_slot(&self) -> std::sync::Arc<std::sync::Mutex<Option<(String, bool)>>> {
        std::sync::Arc::clone(&self.rejected)
    }

    /// Rejects this prompt delivery with a confirmed-unsent error (`BrokenPipe` /
    /// `child_stdin_broken` / `ChannelClosed`) and immediately wakes the waiting daemon without
    /// emitting `TurnActivated` or marking `acked` (R22-01).
    pub fn reject_confirmed_unsent(&self, error: impl Into<String>) {
        if let Ok(mut g) = self.rejected.lock() {
            *g = Some((error.into(), true));
        }
        let _ = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
    }

    /// Rejects this prompt delivery with an uncertain outcome (e.g. `WriteAckTimedOut` where the
    /// write remains `InFlight` in the shim ledger) without cancelling SQLite `'prepared'` (R22-03).
    pub fn reject_uncertain(&self, error: impl Into<String>) {
        if let Ok(mut g) = self.rejected.lock() {
            *g = Some((error.into(), false));
        }
        let _ = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
    }

    /// Returns `true` iff `acknowledge*()` has already executed (`Acquire` ordering) (R10-01).
    pub fn is_acknowledged(&self) -> bool {
        self.acked.load(std::sync::atomic::Ordering::Acquire)
    }

    /// Async driver-loop acknowledgment (R11-01): awaits sending `DriverEvent::TurnActivated`
    /// onto `evt_tx` strictly BEFORE setting `acked = true` and resolving the `oneshot` receipt,
    /// guaranteeing backpressure-safe FIFO ordering even when `evt_tx` is full.
    pub async fn acknowledge_on(
        &self,
        message_id: Option<String>,
        evt_tx: &mpsc::Sender<DriverEvent>,
        turn_id: &str,
    ) {
        if !self
            .barrier_emitted
            .swap(true, std::sync::atomic::Ordering::AcqRel)
        {
            let _ = evt_tx
                .send(DriverEvent::TurnActivated {
                    turn_id: turn_id.to_string(),
                    message_id: message_id.clone(),
                })
                .await;
        }
        self.complete_ack_only(message_id);
    }

    /// Acknowledges delivery WITHOUT emitting `DriverEvent::TurnActivated` (used when a driver
    /// deduplicates a retried `message_id` or injects a native mid-turn steer directly into the
    /// running upstream turn). Does NOT mark `deferred_priority` because the prompt is NOT waiting
    /// in an in-memory driver queue (R12-01 / R15-01).
    pub fn acknowledge_without_activating(&self, message_id: Option<String>) {
        self.barrier_emitted
            .store(true, std::sync::atomic::Ordering::Release);
        self.complete_ack_only(message_id);
    }

    /// Acknowledges delivery WITHOUT emitting `DriverEvent::TurnActivated` AND signals that this
    /// prompt was parked in a driver-internal in-memory queue (`priority`) before reaching the
    /// upstream peer, so the daemon durably persists it in `driver_deferred_prompts` until
    /// `DriverEvent::TurnActivated` confirms actual peer delivery (R15-01).
    pub fn acknowledge_deferred_in_queue(
        &self,
        message_id: Option<String>,
        priority: DeferredPromptPriority,
    ) {
        self.deferred_priority
            .store(priority.as_u8(), std::sync::atomic::Ordering::Release);
        self.barrier_emitted
            .store(true, std::sync::atomic::Ordering::Release);
        self.complete_ack_only(message_id);
    }

    /// Confirms that the driver's command receive loop dequeued the `SendPrompt` command.
    /// If bound to an ordered `evt_tx` stream and `TurnActivated` has not yet been emitted,
    /// enqueues `DriverEvent::TurnActivated` onto that `evt_tx` strictly BEFORE setting
    /// `acked = true` and waking `oneshot::Sender` (R10-01 / R11-01).
    /// Idempotent and poison-safe (zero `unwrap`/`expect`).
    pub fn acknowledge(&self, message_id: Option<String>) {
        if let Some((ref tid, ref mid_hint, ref weak_evt_tx)) = self.turn_barrier
            && !self
                .barrier_emitted
                .swap(true, std::sync::atomic::Ordering::AcqRel)
            && let Some(evt_tx) = weak_evt_tx.upgrade()
        {
            let turn_evt = DriverEvent::TurnActivated {
                turn_id: tid.clone(),
                message_id: message_id.clone().or_else(|| mid_hint.clone()),
            };
            match evt_tx.try_send(turn_evt) {
                Ok(()) | Err(mpsc::error::TrySendError::Closed(_)) => {}
                Err(mpsc::error::TrySendError::Full(ev)) => {
                    if let Ok(rt) = tokio::runtime::Handle::try_current() {
                        rt.spawn(async move {
                            let _ = evt_tx.send(ev).await;
                        });
                    }
                }
            }
        }
        self.complete_ack_only(message_id);
    }

    fn complete_ack_only(&self, message_id: Option<String>) {
        let sender = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
        if let Some(tx) = sender {
            self.acked.store(true, std::sync::atomic::Ordering::Release);
            let _ = tx.send(message_id);
        }
    }
}

type PermissionDeliveryTx = tokio::sync::oneshot::Sender<Result<(), String>>;

/// One-shot wire-delivery confirmation for `DriverCommand::ResolvePermission` (R20-03).
/// Kept cheaply `Clone`-able via `Arc<Mutex<Option<oneshot::Sender<...>>>>` so `DriverCommand`
/// keeps `#[derive(Debug, Clone)]`.
#[derive(Clone)]
pub struct PermissionDeliveryReceipt {
    tx: Arc<std::sync::Mutex<Option<PermissionDeliveryTx>>>,
}

impl std::fmt::Debug for PermissionDeliveryReceipt {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let pending = self.tx.lock().map(|g| g.is_some()).unwrap_or(false);
        f.debug_struct("PermissionDeliveryReceipt")
            .field("pending", &pending)
            .finish()
    }
}

impl PermissionDeliveryReceipt {
    pub fn new() -> (Self, tokio::sync::oneshot::Receiver<Result<(), String>>) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        (
            Self {
                tx: Arc::new(std::sync::Mutex::new(Some(tx))),
            },
            rx,
        )
    }

    pub fn confirm_ok(&self) {
        if let Some(tx) = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
        {
            let _ = tx.send(Ok(()));
        }
    }

    pub fn confirm_err(&self, err: impl Into<String>) {
        if let Some(tx) = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
        {
            let _ = tx.send(Err(err.into()));
        }
    }
}

type ConfirmUncertainPromptTx = tokio::sync::oneshot::Sender<bool>;

/// One-shot acknowledgment for `DriverCommand::ConfirmUncertainPrompt` (R23-01).
/// Resolves to `true` when the live driver promoted a matching timed-out prompt into active turn
/// state, or `false` when it had already been promoted (e.g. by early peer stdout) or was absent.
#[derive(Clone)]
pub struct ConfirmUncertainPromptReceipt {
    tx: Arc<std::sync::Mutex<Option<ConfirmUncertainPromptTx>>>,
}

impl std::fmt::Debug for ConfirmUncertainPromptReceipt {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let pending = self.tx.lock().map(|g| g.is_some()).unwrap_or(false);
        f.debug_struct("ConfirmUncertainPromptReceipt")
            .field("pending", &pending)
            .finish()
    }
}

impl ConfirmUncertainPromptReceipt {
    pub fn new() -> (Self, tokio::sync::oneshot::Receiver<bool>) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        (
            Self {
                tx: Arc::new(std::sync::Mutex::new(Some(tx))),
            },
            rx,
        )
    }

    pub fn resolve(&self, promoted: bool) {
        if let Some(tx) = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
        {
            let _ = tx.send(promoted);
        }
    }
}

type WriteStatusQueryTx =
    tokio::sync::oneshot::Sender<Option<orbit_shim::ShimWriteStatusQueryResult>>;

/// One-shot acknowledgment for `DriverCommand::QueryWriteStatus` (R25-01).
/// Allows `orbit-daemon` to query the surviving shim's non-blocking `WriteIdempotencyLedger`
/// **in-band** over the live driver's ALREADY-ATTACHED UDS even when the socket path on disk has
/// been temporarily moved/unlinked.
#[derive(Clone)]
pub struct WriteStatusQueryReceipt {
    tx: Arc<std::sync::Mutex<Option<WriteStatusQueryTx>>>,
}

impl std::fmt::Debug for WriteStatusQueryReceipt {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let pending = self.tx.lock().map(|g| g.is_some()).unwrap_or(false);
        f.debug_struct("WriteStatusQueryReceipt")
            .field("pending", &pending)
            .finish()
    }
}

impl WriteStatusQueryReceipt {
    pub fn new() -> (
        Self,
        tokio::sync::oneshot::Receiver<Option<orbit_shim::ShimWriteStatusQueryResult>>,
    ) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        (
            Self {
                tx: Arc::new(std::sync::Mutex::new(Some(tx))),
            },
            rx,
        )
    }

    pub fn resolve(&self, result: Option<orbit_shim::ShimWriteStatusQueryResult>) {
        if let Some(tx) = self
            .tx
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
        {
            let _ = tx.send(result);
        }
    }
}

const CTRL_STATE_PENDING: u8 = 0;
const CTRL_STATE_DISPATCHED: u8 = 1;
const CTRL_STATE_CANCELLED: u8 = 2;

/// Subset of fields physically delivered to the peer before a mid-batch transport failure (`R36-02`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ControlAppliedFields {
    pub mode: Option<SessionMode>,
    pub model: Option<String>,
    pub effort: Option<ReasoningEffort>,
    pub fast_mode: Option<bool>,
}

impl ControlAppliedFields {
    pub fn is_empty(&self) -> bool {
        self.mode.is_none()
            && self.model.is_none()
            && self.effort.is_none()
            && self.fast_mode.is_none()
    }
}

/// Fields already durably persisted onto `agents` inside `orbit-store`'s `IMMEDIATE` control
/// settlement transaction (respecting monotonic `rpc_id_num` ordering, `R38-02`). Daemon setters
/// MUST NOT overwrite these fields after receiving the receipt; instead they read back authoritative
/// SQLite state so out-of-order late confirmations can never revert newer values!
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ControlPersistedFields {
    pub mode: bool,
    pub model: bool,
    pub effort: bool,
    pub fast_mode: bool,
}

impl ControlPersistedFields {
    pub fn any(&self) -> bool {
        self.mode || self.model || self.effort || self.fast_mode
    }

    pub fn mark_field(&mut self, field: &str) {
        match field {
            "mode" => self.mode = true,
            "model" => self.model = true,
            "effort" => self.effort = true,
            "fast_mode" => self.fast_mode = true,
            _ => {}
        }
    }
}

/// Authoritative driver outcome for live runtime control commands (`R36-01` / `R36-02` / `R38-02`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ControlCommandOutcome {
    /// All requested sub-operations persisted & confirmed (or local-only).
    Applied { persisted: ControlPersistedFields },
    /// Rejected before ANY outbound bytes were written, on write failure, peer rejection, or
    /// SQLite settlement failure.
    Rejected { error: String },
    /// Earlier sub-operations succeeded before a subsequent step failed. Daemon reconciles ONLY
    /// non-persisted `applied` fields so local DB converges with the peer while returning `Err`.
    PartialDelivery {
        error: String,
        applied: ControlAppliedFields,
        persisted: ControlPersistedFields,
        transport_failure: bool,
    },
}

impl ControlCommandOutcome {
    pub const fn applied_local_only() -> Self {
        Self::Applied {
            persisted: ControlPersistedFields {
                mode: false,
                model: false,
                effort: false,
                fast_mode: false,
            },
        }
    }
}

type ControlAckSlot =
    Arc<std::sync::Mutex<Option<tokio::sync::oneshot::Sender<ControlCommandOutcome>>>>;

/// Caller-side handle for awaiting or cancelling a live control command (`R36-01`). Holds ONLY
/// the shared atomic cancellation gate and `oneshot::Receiver` (NEVER the `oneshot::Sender`), so
/// if the driver actor exits and drops `ControlCommandReceipt`, `rx` resolves immediately with
/// `RecvError`.
pub struct ControlCommandHandle {
    op_id: String,
    state: Arc<std::sync::atomic::AtomicU8>,
    pub rx: tokio::sync::oneshot::Receiver<ControlCommandOutcome>,
}

impl ControlCommandHandle {
    pub fn op_id(&self) -> &str {
        &self.op_id
    }

    /// Atomically transitions `Pending -> Cancelled` on caller timeout (`R36-01`). Returns `true`
    /// if the command was cancelled strictly before the driver began executing it; returns `false`
    /// if dispatch had already begun (caller MUST treat as in-flight and reconcile via `op_id`).
    pub fn cancel_if_pending(&self) -> bool {
        self.state
            .compare_exchange(
                CTRL_STATE_PENDING,
                CTRL_STATE_CANCELLED,
                std::sync::atomic::Ordering::AcqRel,
                std::sync::atomic::Ordering::Acquire,
            )
            .is_ok()
    }
}

impl Drop for ControlCommandHandle {
    /// Atomically cancels a still-`Pending` queued command whenever the caller task drops/aborts
    /// before the driver dequeues it (`R37-03`). Commands already claimed as `Dispatched` remain
    /// untouched so `R37-02`'s caller-independent durable reconciliation path completes them.
    fn drop(&mut self) {
        let _ = self.cancel_if_pending();
    }
}

/// Cloneable one-shot receipt + atomic cancellation gate for live runtime `SetMode` / `SetConfig`
/// / `UpdateSettings` control RPCs (`R35-02` / `R36-01` / `R36-02`).
#[derive(Debug, Clone)]
pub struct ControlCommandReceipt {
    op_id: String,
    state: Arc<std::sync::atomic::AtomicU8>,
    tx: ControlAckSlot,
}

impl ControlCommandReceipt {
    pub fn new() -> (Self, ControlCommandHandle) {
        let (tx, rx) = tokio::sync::oneshot::channel();
        let op_id = format!("ctrl_{}", uuid::Uuid::new_v4().simple());
        let state = Arc::new(std::sync::atomic::AtomicU8::new(CTRL_STATE_PENDING));
        (
            Self {
                op_id: op_id.clone(),
                state: Arc::clone(&state),
                tx: Arc::new(std::sync::Mutex::new(Some(tx))),
            },
            ControlCommandHandle { op_id, state, rx },
        )
    }

    pub fn op_id(&self) -> &str {
        &self.op_id
    }

    /// Atomically transitions `Pending -> Dispatched`. Returns `false` if the caller already
    /// timed out and cancelled this queued command before execution began (`R36-01`), in which
    /// case the driver MUST skip it with 0 DB mutations and 0 bytes written to `shim.stdin`.
    pub fn try_begin_dispatch(&self) -> bool {
        self.state
            .compare_exchange(
                CTRL_STATE_PENDING,
                CTRL_STATE_DISPATCHED,
                std::sync::atomic::Ordering::AcqRel,
                std::sync::atomic::Ordering::Acquire,
            )
            .is_ok()
    }

    pub fn send(&self, outcome: ControlCommandOutcome) {
        if let Ok(mut guard) = self.tx.lock()
            && let Some(tx) = guard.take()
        {
            let _ = tx.send(outcome);
        }
    }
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
        model: Option<String>,
    },
    /// Authoritative delivery lifecycle transition for queued/dispatched/settled/dropped
    /// agent-originated messages & finish notifications.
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
            resets_at,
            message: trimmed.to_string(),
        };
    }

    let explicit_entitlement_phrase = lower.contains("usage_limit_reached")
        || lower.contains("usage limit reached")
        || lower.contains("quota exhausted")
        || lower.contains("quota exceeded")
        || lower.contains("out of quota")
        || lower.contains("insufficient_quota")
        || lower.contains("exceeded your current quota")
        || lower.contains("weekly limit")
        || lower.contains("5-hour limit")
        || lower.contains("5h limit")
        || lower.contains("billing hard limit")
        || lower.contains("credits depleted")
        || lower.contains("credit balance is too low");

    let resets_far_ahead = resets_at.is_some_and(|r| {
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
            resets_at,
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
            resets_at,
            message: trimmed.to_string(),
        };
    }

    QuotaSignal {
        kind: QuotaSignalKind::Unknown,
        status_code,
        retry_after_secs,
        resets_at,
        message: trimmed.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::{DriverCommand, PromptDeliveryReceipt, PromptMessageIdDeduper, PromptOrigin};

    #[test]
    fn prompt_message_id_deduper_is_idempotent_and_bounded() {
        let mut deduper = PromptMessageIdDeduper::default();
        assert!(!deduper.is_duplicate_and_record(None));
        assert!(!deduper.is_duplicate_and_record(Some("   ")));
        assert!(!deduper.is_duplicate_and_record(Some("u_q_1")));
        assert!(deduper.is_duplicate_and_record(Some("u_q_1")));
        assert!(deduper.is_duplicate_and_record(Some(" u_q_1 ")));
        for i in 0..PromptMessageIdDeduper::MAX_ENTRIES {
            assert!(!deduper.is_duplicate_and_record(Some(&format!("u_fill_{i}"))));
        }
        // Oldest entry ("u_q_1") was evicted once the bounded FIFO window filled.
        assert!(!deduper.is_duplicate_and_record(Some("u_q_1")));
    }

    #[tokio::test]
    async fn prompt_delivery_receipt_acknowledges_once_and_errors_when_dropped_unacked() {
        let (receipt, rx) = PromptDeliveryReceipt::pair();
        let acked_flag = receipt.acked_flag();
        assert!(!receipt.is_acknowledged());
        assert!(!acked_flag.load(std::sync::atomic::Ordering::Acquire));
        let cmd = DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "hi".into(),
            behavior: orbit_protocol::ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: Some("u_q_1".into()),
            delivery_receipt: Some(receipt),
        };
        cmd.acknowledge_delivery();
        assert!(acked_flag.load(std::sync::atomic::Ordering::Acquire));
        cmd.acknowledge_delivery(); // idempotent
        assert_eq!(rx.await.expect("acked"), Some("u_q_1".to_string()));

        let (receipt2, rx2) = PromptDeliveryReceipt::pair();
        let acked_flag2 = receipt2.acked_flag();
        drop(receipt2);
        assert!(
            rx2.await.is_err(),
            "dropping receipt without acknowledge must fail receiver immediately even while acked_flag is retained"
        );
        assert!(!acked_flag2.load(std::sync::atomic::Ordering::Acquire));

        // R11-01: event-stream bound receipt enqueues TurnActivated STRICTLY AFTER any queued
        // prior-turn event on the same evt_tx FIFO channel (both sync and async paths).
        let (evt_tx, mut evt_rx) = tokio::sync::mpsc::channel::<super::DriverEvent>(8);
        evt_tx
            .send(super::DriverEvent::AssistantText {
                item_id: "a_final".into(),
                text: "turn A".into(),
                streaming: false,
            })
            .await
            .expect("send A");
        let (receipt3, rx3) = PromptDeliveryReceipt::pair_with_event_stream(
            "t_b".into(),
            Some("u_b".into()),
            evt_tx.downgrade(),
        );
        let cmd3 = DriverCommand::SendPrompt {
            turn_id: "t_b".into(),
            prompt: "B".into(),
            behavior: orbit_protocol::ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: Some("u_b".into()),
            delivery_receipt: Some(receipt3),
        };
        cmd3.acknowledge_delivery();
        cmd3.acknowledge_delivery(); // idempotent: TurnActivated emitted strictly once
        assert_eq!(rx3.await.expect("acked 3"), Some("u_b".to_string()));
        assert!(matches!(
            evt_rx.try_recv().expect("ev1"),
            super::DriverEvent::AssistantText { item_id, .. } if item_id == "a_final"
        ));
        assert!(matches!(
            evt_rx.try_recv().expect("ev2"),
            super::DriverEvent::TurnActivated { turn_id, message_id }
                if turn_id == "t_b" && message_id.as_deref() == Some("u_b")
        ));
        assert!(evt_rx.try_recv().is_err());

        // Async acknowledge_delivery_on also enforces FIFO ordering strictly once.
        evt_tx
            .send(super::DriverEvent::Notice {
                level: "info".into(),
                message: "tail B".into(),
            })
            .await
            .expect("send B");
        let (receipt4, rx4) = PromptDeliveryReceipt::pair_with_event_stream(
            "t_c".into(),
            Some("u_c".into()),
            evt_tx.downgrade(),
        );
        let cmd4 = DriverCommand::SendPrompt {
            turn_id: "t_c".into(),
            prompt: "C".into(),
            behavior: orbit_protocol::ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: Some("u_c".into()),
            delivery_receipt: Some(receipt4),
        };
        cmd4.acknowledge_delivery_on(&evt_tx).await;
        assert_eq!(rx4.await.expect("acked 4"), Some("u_c".to_string()));
        assert!(matches!(
            evt_rx.try_recv().expect("ev3"),
            super::DriverEvent::Notice { message, .. } if message == "tail B"
        ));
        assert!(matches!(
            evt_rx.try_recv().expect("ev4"),
            super::DriverEvent::TurnActivated { turn_id, message_id }
                if turn_id == "t_c" && message_id.as_deref() == Some("u_c")
        ));
        assert!(evt_rx.try_recv().is_err());

        // R12-02: WeakSender held by PromptDeliveryReceipt NEVER prevents evt_rx EOF once the
        // provider actor drops the sole strong `evt_tx`.
        let weak_handle = evt_tx.downgrade();
        let (_receipt5, _rx5) = PromptDeliveryReceipt::pair_with_event_stream(
            "t_d".into(),
            Some("u_d".into()),
            weak_handle.clone(),
        );
        drop(evt_tx);
        assert!(
            evt_rx.recv().await.is_none(),
            "evt_rx MUST reach EOF immediately when provider drops strong evt_tx"
        );
        assert!(weak_handle.upgrade().is_none());
    }

    /// R20-01: Verifies ALL 6 production provider drivers (`acp_generic`, `acp_providers`, `pi`,
    /// `claude`, `codex`, `antigravity`) NEVER treat `AttachAck.latest_seq` as an already-consumed
    /// cursor when `shim_after_seq == Some(0)` and `latest_seq == 2`:
    /// - Initial `ShimFrameBoundary` emitted is `0` (not `2`) and `shim_seq_tracker` stays `<= 1`;
    /// - Inbound `DriverCommand::SendPrompt` waits in `cmd_rx` with 0 `StdinLine` writes and an
    ///   unacknowledged `PromptDeliveryReceipt` until frame 2 is actually released;
    /// - Once frame 2 arrives, replay finishes, `ShimFrameBoundary(2)` is emitted, and the queued
    ///   `SendPrompt` is dispatched cleanly.
    #[cfg(unix)]
    #[tokio::test]
    async fn r20_01_all_six_providers_hold_inbound_send_prompt_until_replay_reaches_attach_ack_latest_seq()
     {
        use orbit_protocol::{
            AcpAgentSource, AcpAgentSpec, ActiveTurnBehavior, ProviderKind, SessionMode,
        };
        use orbit_shim::ShimFrame;
        use std::collections::HashMap;
        use std::sync::Arc;
        use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        use tokio::net::UnixListener;
        use tokio::sync::Notify;

        #[derive(Clone, Copy, Debug)]
        enum SixProvider {
            AcpGeneric,
            AcpProviders,
            Pi,
            Claude,
            Codex,
            Antigravity,
        }

        let cases = [
            (
                SixProvider::AcpGeneric,
                ProviderKind::Acp,
                r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":1,"size":100}}}"#,
                r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":2,"size":100}}}"#,
            ),
            (
                SixProvider::AcpProviders,
                ProviderKind::OpenCode,
                r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":1,"size":100}}}"#,
                r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":2,"size":100}}}"#,
            ),
            (
                SixProvider::Pi,
                ProviderKind::Pi,
                r#"{"type":"notice","level":"info","message":"frame1"}"#,
                r#"{"type":"notice","level":"info","message":"frame2"}"#,
            ),
            (
                SixProvider::Claude,
                ProviderKind::ClaudeCode,
                r#"{"type":"system","subtype":"status","status":"frame1"}"#,
                r#"{"type":"system","subtype":"status","status":"frame2"}"#,
            ),
            (
                SixProvider::Codex,
                ProviderKind::Codex,
                r#"{"method":"codex/event/heartbeat","params":{"step":1}}"#,
                r#"{"method":"codex/event/heartbeat","params":{"step":2}}"#,
            ),
            (
                SixProvider::Antigravity,
                ProviderKind::Antigravity,
                r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":1,"size":100}}}"#,
                r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":2,"size":100}}}"#,
            ),
        ];

        let root = std::env::temp_dir().join(format!(
            "o_r20_6prov_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&root).expect("mkdir root");

        for (case, provider, frame1_json, frame2_json) in cases {
            let sock = root.join(format!("{case:?}.sock"));
            let listener = UnixListener::bind(&sock).expect("bind mock shim");
            let release_f2 = Arc::new(Notify::new());
            let release_f2_srv = Arc::clone(&release_f2);
            let stdin_writes = Arc::new(AtomicUsize::new(0));
            let stdin_writes_srv = Arc::clone(&stdin_writes);
            let f1 = frame1_json.to_string();
            let f2 = frame2_json.to_string();

            let srv = tokio::spawn(async move {
                let Ok((stream, _)) = listener.accept().await else {
                    return;
                };
                let (read_half, mut write_half) = stream.into_split();
                let mut reader = BufReader::new(read_half).lines();
                let mut attached = false;
                while let Ok(Some(raw)) = reader.next_line().await {
                    let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) else {
                        continue;
                    };
                    if let ShimFrame::Attach { .. } = frame {
                        attached = true;
                        break;
                    }
                }
                if !attached {
                    return;
                }
                let ack = ShimFrame::AttachAck {
                    latest_seq: 2,
                    earliest_buffered_seq: 0,
                    dispatched_prompts: Vec::new(),
                    prompt_tracking: true,
                    tracking_truncated: false,
                    evicted_through_seq: None,
                    write_stdin_ack_supported: false,
                    write_idempotency_supported: false,
                    shim_instance_id: None,
                    exit_ledger_path: None,
                    dispatched_control_ids: Vec::new(),
                    control_tracking: false,
                };
                let mut ack_line = serde_json::to_string(&ack).expect("ser ack");
                ack_line.push('\n');
                let _ = write_half.write_all(ack_line.as_bytes()).await;
                let frame1 = ShimFrame::StdoutLine {
                    line: f1,
                    seq: Some(1),
                };
                let mut f1_line = serde_json::to_string(&frame1).expect("ser f1");
                f1_line.push('\n');
                let _ = write_half.write_all(f1_line.as_bytes()).await;
                let _ = write_half.flush().await;

                let reader_task = tokio::spawn(async move {
                    while let Ok(Some(raw)) = reader.next_line().await {
                        if let Ok(ShimFrame::WriteStdin { .. }) =
                            serde_json::from_str::<ShimFrame>(&raw)
                        {
                            stdin_writes_srv.fetch_add(1, Ordering::SeqCst);
                        }
                    }
                });

                release_f2_srv.notified().await;
                let frame2 = ShimFrame::StdoutLine {
                    line: f2,
                    seq: Some(2),
                };
                let mut f2_line = serde_json::to_string(&frame2).expect("ser f2");
                f2_line.push('\n');
                let _ = write_half.write_all(f2_line.as_bytes()).await;
                let _ = write_half.flush().await;

                tokio::time::sleep(std::time::Duration::from_millis(600)).await;
                reader_task.abort();
            });

            let tracker = Arc::new(AtomicU64::new(0));
            let acp_spec = if matches!(case, SixProvider::AcpGeneric) {
                Some(AcpAgentSpec {
                    id: "mock-acp".into(),
                    name: "Mock ACP".into(),
                    description: "R20-01 mock".into(),
                    command: "true".into(),
                    args: Vec::new(),
                    env: HashMap::new(),
                    install_hint: None,
                    homepage: None,
                    version: None,
                    source: AcpAgentSource::Custom,
                    enabled: true,
                })
            } else {
                None
            };
            let cfg = super::SessionLaunchConfig {
                sandbox: None,
                egress_proxy_url: None,
                agent_id: format!("ag_r20_{case:?}"),
                provider,
                executable: std::path::PathBuf::from("true"),
                orbit_exe: std::path::PathBuf::from("true"),
                shim_socket: sock.clone(),
                runtime_dir: root.clone(),
                cwd: root.clone(),
                extra_dirs: Vec::new(),
                attachments_dir: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                resume_session_id: Some("s1".into()),
                fork_from_session_id: None,
                native_fork_only: false,
                mcp_spec: None,
                system_prompt_append: None,
                extra_env: HashMap::new(),
                reattach_existing_shim: true,
                shim_after_seq: Some(0),
                shim_seq_tracker: Arc::clone(&tracker),
                persisted_active_turn_id: None,
                persisted_turn_step_seq: 0,
                persisted_open_assistant_segments: Vec::new(),
                persisted_deferred_prompts: Vec::new(),
                persisted_settled_turn_ids: std::collections::HashSet::new(),
                persisted_reattach_state: super::ReattachPersistenceContext::default(),
                fallback_handoff_context: None,
                persisted_running_bg_tasks: Vec::new(),
                persisted_bg_wait: false,
                persisted_initializing: false,
                acp_agent_id: acp_spec.as_ref().map(|s| s.id.clone()),
                acp_spec,
            };

            let mut handle = crate::spawn_provider_session(cfg)
                .await
                .unwrap_or_else(|e| panic!("spawn {case:?} failed: {e}"));

            // Drain initial events up through frame 1 boundary and verify NO boundary >= 2 is
            // emitted while frame 2 is held (`boot_seq == 0` emits nothing, frame 1 emits 1).
            let mut saw_boundary_1 = false;
            let init_deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
            while !saw_boundary_1 && tokio::time::Instant::now() < init_deadline {
                match tokio::time::timeout(
                    std::time::Duration::from_millis(200),
                    handle.evt_rx.recv(),
                )
                .await
                {
                    Ok(Some(super::DriverEvent::ShimFrameBoundary { seq })) => {
                        assert!(
                            seq <= 1,
                            "{case:?}: MUST NOT emit ShimFrameBoundary({seq}) > 1 while frame 2 is held!"
                        );
                        if seq == 1 {
                            saw_boundary_1 = true;
                        }
                    }
                    Ok(Some(_)) => {}
                    _ => break,
                }
            }
            assert!(
                saw_boundary_1,
                "{case:?}: expected initial boundary 1 before frame 2 release"
            );
            assert!(
                tracker.load(Ordering::Relaxed) <= 1,
                "{case:?}: shim_seq_tracker MUST NOT advance to AttachAck.latest_seq=2 before frame 2 arrives"
            );

            // Send inbound SendPrompt while frame 2 is held -> MUST stay gated!
            let (receipt, mut receipt_rx) = PromptDeliveryReceipt::pair();
            handle
                .cmd_tx
                .send(DriverCommand::SendPrompt {
                    turn_id: "t_gated".into(),
                    prompt: "HELD_CHECK".into(),
                    behavior: ActiveTurnBehavior::Queue,
                    origin: PromptOrigin::Human,
                    message_ids: Vec::new(),
                    message_id: Some("u_r20_gate".into()),
                    delivery_receipt: Some(receipt),
                })
                .await
                .expect("enqueue gated prompt");

            tokio::time::sleep(std::time::Duration::from_millis(180)).await;
            assert!(
                receipt_rx.try_recv().is_err(),
                "{case:?}: SendPrompt receipt MUST remain unacknowledged while replay frame 2 is held!"
            );
            assert_eq!(
                stdin_writes.load(Ordering::SeqCst),
                0,
                "{case:?}: MUST write 0 stdin lines while replay frame 2 is held!"
            );

            // Release frame 2 -> replay completes, boundary 2 emits, and SendPrompt dispatches!
            release_f2.notify_one();
            let acked = tokio::time::timeout(std::time::Duration::from_secs(2), receipt_rx)
                .await
                .unwrap_or_else(|_| panic!("{case:?}: SendPrompt was not unblocked after frame 2"))
                .expect("receipt channel");
            assert_eq!(acked.as_deref(), Some("u_r20_gate"));

            let mut saw_boundary_2 = false;
            let done_deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
            while !saw_boundary_2 && tokio::time::Instant::now() < done_deadline {
                match tokio::time::timeout(
                    std::time::Duration::from_millis(200),
                    handle.evt_rx.recv(),
                )
                .await
                {
                    Ok(Some(super::DriverEvent::ShimFrameBoundary { seq: 2 })) => {
                        saw_boundary_2 = true;
                    }
                    Ok(Some(_)) => {}
                    _ => break,
                }
            }
            assert!(saw_boundary_2, "{case:?}: expected ShimFrameBoundary(2)");
            let write_dl = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
            while stdin_writes.load(Ordering::SeqCst) == 0 && tokio::time::Instant::now() < write_dl
            {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            assert!(
                stdin_writes.load(Ordering::SeqCst) >= 1,
                "{case:?}: expected SendPrompt stdin write after frame 2 released"
            );

            let _ = handle.cmd_tx.send(DriverCommand::Shutdown).await;
            let _ = tokio::time::timeout(std::time::Duration::from_secs(2), srv).await;
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// R26-01 & R26-03 unit regression:
    /// - `PendingAttributionBuffer` keeps at most 512 frames resident in RAM, spills frames
    ///   513..N (including interleaved `StderrLine` frames) into a private temporary NDJSON file
    ///   without EVER dropping `part001|`, freezes `oldest_seq` at the earliest unattributed seq,
    ///   replays all frames in strict FIFO order with `ReplaySpillQueue::mem_len() <= 512`, and
    ///   auto-deletes the spill file on EOF and on `Drop`.
    /// - Exceeding the spill byte cap or hitting an unwritable spill dir returns `Err(...)`
    ///   fail-closed without silently discarding earlier frames.
    #[test]
    fn r26_03_pending_attribution_buffer_disk_spill_and_fail_closed() {
        use super::{PendingAttributionBuffer, ReplaySpillQueue};
        let uniq = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
            % 100_000_000;
        let dir = std::env::temp_dir().join(format!("o_r26_buf_{}_{}", std::process::id(), uniq));
        std::fs::create_dir_all(&dir).expect("mkdir");

        // 1. 640 frames (512 RAM + 128 disk spill) including an interleaved StderrLine at seq 10.
        let mut buf = PendingAttributionBuffer::with_limits(
            dir.clone(),
            PendingAttributionBuffer::MAX_MEM_FRAMES,
            PendingAttributionBuffer::DEFAULT_MAX_SPILL_BYTES,
        );
        for i in 1..=640usize {
            let seq = (i as u64) + 4; // 5..=644
            if i == 6 {
                buf.push_frame(orbit_shim::ShimFrame::StderrLine {
                    line: "stderr-log-line".into(),
                    seq: Some(seq),
                })
                .expect("push stderr");
            } else {
                buf.push_stdout(Some(seq), format!("part{i:03}|"))
                    .expect("push stdout");
            }
        }
        assert_eq!(buf.mem_len(), 512, "RAM residency must stay capped at 512");
        assert_eq!(buf.spilled_len(), 128, "overflow frames must spill to disk");
        assert_eq!(buf.total_len(), 640);
        assert_eq!(buf.oldest_seq(), Some(5));
        let spill_path = buf.spill_path().expect("spill path").to_path_buf();
        assert!(spill_path.exists(), "spill file must exist during overflow");

        let mut replay = ReplaySpillQueue::default();
        buf.drain_into_replay(
            &mut replay,
            Some(orbit_shim::ShimFrame::StdoutLine {
                line: "trailing-end-rpc".into(),
                seq: Some(645),
            }),
        )
        .expect("drain into replay");
        assert!(buf.is_empty());
        assert_eq!(buf.oldest_seq(), None);
        assert!(
            replay.mem_len() <= 512,
            "replay queue must strictly honor <= 512 RAM cap even with trailing frame (got {})",
            replay.mem_len()
        );

        let mut drained = Vec::new();
        while let Some(frame) = replay.pop_front().expect("pop") {
            drained.push(frame);
        }
        assert_eq!(drained.len(), 641);
        assert!(
            !spill_path.exists(),
            "spill file must be unlinked automatically once EOF is reached"
        );
        assert!(matches!(
            &drained[0],
            orbit_shim::ShimFrame::StdoutLine { line, seq: Some(5) } if line == "part001|"
        ));
        assert!(matches!(
            &drained[5],
            orbit_shim::ShimFrame::StderrLine { line, seq: Some(10) } if line == "stderr-log-line"
        ));
        assert!(matches!(
            &drained[512],
            orbit_shim::ShimFrame::StdoutLine { line, seq: Some(517) } if line == "part513|"
        ));
        assert!(matches!(
            &drained[640],
            orbit_shim::ShimFrame::StdoutLine { line, seq: Some(645) } if line == "trailing-end-rpc"
        ));

        // 2. Fail-closed on spill byte cap & automatic Drop cleanup.
        let mut capped = PendingAttributionBuffer::with_limits(dir.clone(), 2, 128);
        capped.push_stdout(Some(5), "m1".into()).expect("m1");
        capped.push_stdout(Some(6), "m2".into()).expect("m2");
        capped.push_stdout(Some(7), "s1".into()).expect("s1");
        let capped_spill = capped.spill_path().expect("capped spill").to_path_buf();
        assert!(capped_spill.exists());
        let err = capped.push_stdout(Some(8), "X".repeat(256));
        assert!(err.is_err(), "exceeding spill cap must fail closed");
        // Leading frame must still be intact (never evicted).
        assert_eq!(capped.mem_len(), 2);
        assert_eq!(capped.oldest_seq(), Some(5));
        drop(capped);
        assert!(
            !capped_spill.exists(),
            "Drop must delete temporary spill file"
        );

        // 3. Fail-closed on unwritable/missing spill directory.
        let missing_dir = dir.join("does_not_exist_dir");
        let mut bad = PendingAttributionBuffer::with_limits(missing_dir, 1, 1024);
        bad.push_stdout(Some(5), "m1".into()).expect("m1");
        assert!(
            bad.push_stdout(Some(6), "m2".into()).is_err(),
            "spill creation failure must return Err fail-closed"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// R27-01 / R27-02 / R27-03 / R27-04 unit regression:
    /// - R27-04: `drain_into_replay(..., Some(trailing))` strictly keeps `replay.mem_len() <= 512`
    ///   for BOTH 512-frame and 513-frame buffers (never 513).
    /// - R27-02: `ReplaySpillQueue::pop_next()` drops exhausted spill segments on the final frame
    ///   and explicitly returns `ReplayPopOutcome::Exhausted` on EOF instead of mimicking a UDS
    ///   disconnect.
    /// - R27-01 / R27-03: Persistent attribution journal writes every frame from Frame #1 to disk,
    ///   survives simulated process crash (without `Drop`) and `preserve_on_exit`, reloads in
    ///   O(1)-RAM (`mem_len == 0`) FIFO order skipping `<= confirmed_cursor`, and cleans up to 0
    ///   files once `confirmed_cursor >= max_seq`.
    #[test]
    fn r27_01_02_03_04_attribution_journal_ram_cap_and_replay_eof() {
        use super::{
            AttributionJournalConfig, PendingAttributionBuffer, ReplayPopOutcome, ReplaySpillQueue,
            UncertainPromptDispatch, UncertainPromptTracker,
            cleanup_confirmed_attribution_journals, inspect_attribution_journal,
            list_attribution_journals,
        };
        let uniq = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
            % 100_000_000;
        let dir = std::env::temp_dir().join(format!("o_r27_buf_{}_{}", std::process::id(), uniq));
        std::fs::create_dir_all(&dir).expect("mkdir");

        // 1. R27-04: Both 512 + tail and 513 + tail strictly keep ReplaySpillQueue::mem_len() <= 512.
        for count in [512usize, 513usize] {
            let mut buf = PendingAttributionBuffer::with_limits(
                dir.clone(),
                PendingAttributionBuffer::MAX_MEM_FRAMES,
                PendingAttributionBuffer::DEFAULT_MAX_SPILL_BYTES,
            );
            for i in 1..=count {
                buf.push_stdout(Some((i as u64) + 4), format!("part{i:03}|"))
                    .expect("push");
            }
            assert_eq!(buf.mem_len(), 512);
            let mut replay = ReplaySpillQueue::default();
            buf.drain_into_replay(
                &mut replay,
                Some(orbit_shim::ShimFrame::StdoutLine {
                    line: "tail-frame".into(),
                    seq: Some((count as u64) + 5),
                }),
            )
            .expect("drain");
            assert!(
                replay.mem_len() <= 512,
                "R27-04 ({count} + tail): replay.mem_len()={} exceeded 512",
                replay.mem_len()
            );
            // R27-02: exact frame count + immediate empty on final frame + Exhausted outcome.
            let mut popped = 0usize;
            while let ReplayPopOutcome::Frame(_) = replay.pop_next().expect("pop_next") {
                popped += 1;
            }
            assert_eq!(popped, count + 1);
            assert!(replay.is_empty());
            assert!(matches!(
                replay.pop_next().expect("eof"),
                ReplayPopOutcome::Exhausted
            ));
        }

        // 2. R27-01 & R27-03: Persistent journal persists from Frame #1, survives crash/exit,
        //    reloads in O(1) RAM FIFO order, and cleans up cleanly after cursor commit.
        let jcfg = AttributionJournalConfig {
            dir: dir.clone(),
            prefix: "pending_attr_r27test".into(),
            agent_id: "ag_r27".into(),
            shim_generation_id: "sgen_r27".into(),
            shim_instance_id: Some("shinst_r27".into()),
            exit_ledger_path: Some(
                dir.join(".orbit-shim-exit-shinst_r27.json")
                    .to_string_lossy()
                    .to_string(),
            ),
        };
        let mut jbuf = PendingAttributionBuffer::with_persistent_journal(
            jcfg.clone(),
            PendingAttributionBuffer::MAX_MEM_FRAMES,
            PendingAttributionBuffer::DEFAULT_MAX_SPILL_BYTES,
        );
        for i in 1..=513usize {
            jbuf.push_stdout(Some((i as u64) + 4), format!("part{i:03}|"))
                .expect("push journal");
        }
        assert_eq!(jbuf.mem_len(), 512);
        assert_eq!(jbuf.spilled_len(), 1);
        let jpath = jbuf.spill_path().expect("journal path").to_path_buf();
        assert!(jpath.exists());

        let mut tracker = UncertainPromptTracker::default();
        tracker.record(UncertainPromptDispatch {
            turn_id: "turn_d".into(),
            message_id: Some("mid_d".into()),
            prompt: "PROMPT_D".into(),
            message_ids: Vec::new(),
            rpc_key: Some("n:100000".into()),
            rpc_u64: Some(100000),
            is_mid_turn_inject: false,
            codex_next_had_plan_collab: false,
        });
        jbuf.preserve_on_exit(&tracker, Some(0));
        drop(jbuf);
        assert!(
            jpath.exists(),
            "R27-03: preserve_on_exit must retain journal file across Drop"
        );

        let inspected = inspect_attribution_journal(&jpath).expect("inspect");
        assert_eq!(inspected.header.shim_generation_id, "sgen_r27");
        assert_eq!(
            inspected.header.shim_instance_id.as_deref(),
            Some("shinst_r27")
        );
        assert_eq!(inspected.min_seq, Some(5));
        assert_eq!(inspected.max_seq, Some(517));
        assert_eq!(inspected.frame_count, 513);
        assert!(inspected.contiguous_from_min);
        assert_eq!(
            inspected
                .exit_preserved
                .as_ref()
                .and_then(|e| e.uncertain_prompts.first())
                .and_then(|u| u.rpc_key.as_deref()),
            Some("n:100000")
        );

        let mut reloaded =
            ReplaySpillQueue::from_persisted_journals(std::slice::from_ref(&jpath), 4)
                .expect("reload");
        assert_eq!(
            reloaded.mem_len(),
            0,
            "cold-reattach journal reload must stream with 0 RAM preload"
        );
        let mut loaded_lines = Vec::new();
        while let ReplayPopOutcome::Frame(f) = reloaded.pop_next().expect("stream") {
            if let orbit_shim::ShimFrame::StdoutLine { line, seq } = f {
                loaded_lines.push((seq, line));
            }
        }
        assert_eq!(loaded_lines.len(), 513);
        assert_eq!(loaded_lines[0], (Some(5), "part001|".to_string()));
        assert_eq!(loaded_lines[512], (Some(517), "part513|".to_string()));

        assert_eq!(
            cleanup_confirmed_attribution_journals(&dir, "pending_attr_r27test", 4),
            0,
            "must NOT remove unconfirmed journal while cursor < max_seq"
        );
        assert_eq!(
            cleanup_confirmed_attribution_journals(&dir, "pending_attr_r27test", 517),
            1,
            "must remove journal immediately once cursor >= max_seq"
        );
        assert!(list_attribution_journals(&dir, "pending_attr_r27test").is_empty());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn r28_01_03_04_kway_merge_dedup_conflict_version_and_full_range() {
        use super::*;
        use std::collections::VecDeque;
        let dir = std::env::temp_dir().join(format!("orbit_r28_drv_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");

        let write_journal =
            |name: &str, version: u32, inst: Option<&str>, frames: &[(u64, &str)]| {
                let p = dir.join(name);
                let mut out = serde_json::to_string(&AttributionJournalLine::Header(
                    AttributionJournalHeader {
                        version,
                        agent_id: "ag_r28".into(),
                        shim_generation_id: "sgen_r28".into(),
                        shim_instance_id: inst.map(ToOwned::to_owned),
                        exit_ledger_path: None,
                    },
                ))
                .expect("hdr");
                out.push('\n');
                for (seq, text) in frames {
                    let line = serde_json::to_string(&AttributionJournalLine::Frame {
                        frame: orbit_shim::ShimFrame::StdoutLine {
                            line: (*text).to_string(),
                            seq: Some(*seq),
                        },
                    })
                    .expect("frame");
                    out.push_str(&line);
                    out.push('\n');
                }
                std::fs::write(&p, out).expect("write journal");
                p
            };

        // 1. R28-01: Disjoint journals (5..=261, 300..=517) merged with live ring (262..=517 + 518)
        let part_texts: Vec<String> = (1..=513usize).map(|i| format!("part{i:03}|")).collect();
        let seg1_frames: Vec<(u64, &str)> = (5..=261u64)
            .map(|s| (s, part_texts[(s - 5) as usize].as_str()))
            .collect();
        let seg2_frames: Vec<(u64, &str)> = (300..=517u64)
            .map(|s| (s, part_texts[(s - 5) as usize].as_str()))
            .collect();
        let j_seg1 = write_journal("seg1.jsonl", 1, Some("shinst_r28"), &seg1_frames);
        let j_seg2 = write_journal("seg2.jsonl", 1, Some("shinst_r28"), &seg2_frames);

        let mut merger = ReattachJournalRingMerger::from_reattach_state(
            true,
            &[j_seg1.clone(), j_seg2.clone()],
            4,
            262,
            517,
        )
        .expect("merger");
        let mut ring: VecDeque<orbit_shim::ShimFrame> = (262..=517u64)
            .map(|s| orbit_shim::ShimFrame::StdoutLine {
                line: part_texts[(s - 5) as usize].clone(),
                seq: Some(s),
            })
            .collect();
        ring.push_back(orbit_shim::ShimFrame::StdoutLine {
            line: "END_RPC".into(),
            seq: Some(518),
        });

        let mut merged_out: Vec<(u64, String)> = Vec::new();
        loop {
            if merger.should_pop_before_rx().expect("should pop") {
                match merger.pop_ready_before_rx().expect("pop local") {
                    Some(RingFrameAction::Emit(orbit_shim::ShimFrame::StdoutLine {
                        line,
                        seq: Some(s),
                    })) => merged_out.push((s, line)),
                    Some(RingFrameAction::SkipDuplicate) | None => {}
                    other => panic!("unexpected local frame: {other:?}"),
                }
            } else if let Some(rf) = ring.pop_front() {
                match merger.accept_ring_frame(rf).expect("accept ring") {
                    RingFrameAction::Emit(orbit_shim::ShimFrame::StdoutLine {
                        line,
                        seq: Some(s),
                    }) => merged_out.push((s, line)),
                    RingFrameAction::SkipDuplicate => {}
                    other => panic!("unexpected ring frame: {other:?}"),
                }
            } else {
                break;
            }
        }
        assert_eq!(merged_out.len(), 514);
        for i in 0..513usize {
            assert_eq!(merged_out[i].0, (i as u64) + 5);
            assert_eq!(merged_out[i].1, part_texts[i]);
        }
        assert_eq!(merged_out[513], (518, "END_RPC".to_string()));

        // 2. R28-01: Overlapping journals (5..=280, 240..=517) + single-file duplicate frame 6
        let ov1_frames: Vec<(u64, &str)> = (5..=280u64)
            .map(|s| (s, part_texts[(s - 5) as usize].as_str()))
            .collect();
        let ov2_frames: Vec<(u64, &str)> = (240..=517u64)
            .map(|s| (s, part_texts[(s - 5) as usize].as_str()))
            .collect();
        let j_ov1 = write_journal("ov1.jsonl", 1, Some("shinst_r28"), &ov1_frames);
        let j_ov2 = write_journal("ov2.jsonl", 1, Some("shinst_r28"), &ov2_frames);
        let val = validate_attribution_journals_streaming(&[j_ov1.clone(), j_ov2.clone()], 4)
            .expect("validate overlapping");
        assert_eq!(val.unique_frame_count, 513);
        assert_eq!(val.covered_intervals, vec![(5, 517)]);

        let mut dup_single = vec![(5u64, "part001|"), (6u64, "part002|"), (6u64, "part002|")];
        for s in 7..=517u64 {
            dup_single.push((s, part_texts[(s - 5) as usize].as_str()));
        }
        let j_dup = write_journal("dup_single.jsonl", 1, Some("shinst_r28"), &dup_single);
        let val_dup = validate_attribution_journals_streaming(std::slice::from_ref(&j_dup), 4)
            .expect("validate identical dup");
        assert_eq!(val_dup.unique_frame_count, 513);

        // 3. R28-01: Conflicting duplicate frames (single-file, cross-file, AND journal vs ring)
        let j_conf_single = write_journal(
            "conf_single.jsonl",
            1,
            Some("shinst_r28"),
            &[(5, "A"), (6, "B"), (6, "B_MUTATED"), (7, "C")],
        );
        assert!(
            validate_attribution_journals_streaming(std::slice::from_ref(&j_conf_single), 4)
                .is_err(),
            "single-file same-seq conflict MUST fail closed"
        );
        let j_conf_a = write_journal("conf_a.jsonl", 1, Some("shinst_r28"), &[(5, "A"), (6, "B")]);
        let j_conf_b = write_journal(
            "conf_b.jsonl",
            1,
            Some("shinst_r28"),
            &[(6, "B_DIFF"), (7, "C")],
        );
        assert!(
            validate_attribution_journals_streaming(&[j_conf_a, j_conf_b], 4).is_err(),
            "cross-file same-seq conflict MUST fail closed"
        );
        let j_ring_conf = write_journal(
            "ring_conf.jsonl",
            1,
            Some("shinst_r28"),
            &[(5, "A"), (6, "B"), (7, "END_RPC")],
        );
        let mut ring_merger = ReattachJournalRingMerger::from_reattach_state(
            true,
            std::slice::from_ref(&j_ring_conf),
            4,
            6,
            7,
        )
        .expect("ring merger");
        // R29-01: Pure pre-ring frame 5 pops before rx; overlapping frame 6 MUST wait for lock-step
        // verification against `shim.rx` BEFORE emitting frame 6 or trailing frame 7 (END_RPC)!
        assert!(
            ring_merger.should_pop_before_rx().expect("pre-ring 5"),
            "seq 5 < ring_earliest 6 pops directly"
        );
        let popped5 = ring_merger.pop_ready_before_rx().expect("pop 5");
        assert!(matches!(
            popped5,
            Some(RingFrameAction::Emit(orbit_shim::ShimFrame::StdoutLine {
                seq: Some(5),
                ..
            }))
        ));
        assert!(
            !ring_merger
                .should_pop_before_rx()
                .expect("overlap 6 must wait"),
            "R29-01: overlapping seq 6 >= ring_earliest 6 MUST NOT emit ahead of shim.rx"
        );
        let conf_err = ring_merger
            .accept_ring_frame(orbit_shim::ShimFrame::StdoutLine {
                line: "B_TAMPERED".into(),
                seq: Some(6),
            })
            .expect_err(
                "R29-01/R29-03: lock-step conflict MUST fail closed BEFORE emitting 6 or 7",
            );
        assert_eq!(conf_err.seq(), Some(6));
        assert!(conf_err.is_conflict());
        assert!(conf_err.journal_sha256().is_some_and(|h| h.len() == 64));
        assert!(conf_err.live_sha256().is_some_and(|h| h.len() == 64));

        // R29-01: Full 5..=518 lock-step conflict at frame 333 MUST block BEFORE emitting 333 or 518!
        let mut conf_518_frames: Vec<(u64, String)> = (5..=517u64)
            .map(|s| {
                if s == 333 {
                    (s, "DIFFBAD|".to_string())
                } else {
                    (s, part_texts[(s - 5) as usize].clone())
                }
            })
            .collect();
        conf_518_frames.push((518, "END_RPC".to_string()));
        let conf_518_refs: Vec<(u64, &str)> = conf_518_frames
            .iter()
            .map(|(s, t)| (*s, t.as_str()))
            .collect();
        let j_conf_333 = write_journal("conf_333.jsonl", 1, Some("shinst_r28"), &conf_518_refs);
        let mut lockstep_333 = ReattachJournalRingMerger::from_reattach_state(
            true,
            std::slice::from_ref(&j_conf_333),
            4,
            262,
            518,
        )
        .expect("lockstep 333");
        let mut ring_333: VecDeque<orbit_shim::ShimFrame> = (262..=517u64)
            .map(|s| orbit_shim::ShimFrame::StdoutLine {
                line: part_texts[(s - 5) as usize].clone(),
                seq: Some(s),
            })
            .collect();
        ring_333.push_back(orbit_shim::ShimFrame::StdoutLine {
            line: "END_RPC".into(),
            seq: Some(518),
        });
        let mut emitted_before_333: Vec<u64> = Vec::new();
        let mut detected_err: Option<ReattachMergeError> = None;
        loop {
            if lockstep_333.should_pop_before_rx().expect("should pop") {
                match lockstep_333.pop_ready_before_rx() {
                    Ok(Some(RingFrameAction::Emit(f))) => {
                        if let Some(s) = f.seq() {
                            emitted_before_333.push(s);
                        }
                    }
                    Ok(_) => {}
                    Err(e) => {
                        detected_err = Some(e);
                        break;
                    }
                }
            } else if let Some(rf) = ring_333.pop_front() {
                match lockstep_333.accept_ring_frame(rf) {
                    Ok(RingFrameAction::Emit(f)) => {
                        if let Some(s) = f.seq() {
                            emitted_before_333.push(s);
                        }
                    }
                    Ok(RingFrameAction::SkipDuplicate) => {}
                    Err(e) => {
                        detected_err = Some(e);
                        break;
                    }
                }
            } else {
                break;
            }
        }
        let err333 = detected_err.expect("must detect conflict at 333");
        assert_eq!(err333.seq(), Some(333));
        assert!(err333.is_conflict());
        assert_eq!(
            emitted_before_333.last().copied(),
            Some(332),
            "R29-01: MUST stop at 332 and NEVER emit 333 (DIFFBAD|) or 518 (END_RPC)!"
        );

        // 4. R28-03 / N28-01 / R29-05: O(k)-RAM full-range contiguity rejects internal hole (frame 6)
        //    AND strictly rejects out-of-bounds frames past authoritative exit watermark (9 / 10 > 8)!
        let j_hole = write_journal(
            "hole.jsonl",
            1,
            Some("shinst_r28"),
            &[(5, "DDD-head|"), (7, "DDD-final"), (8, "END_RPC")],
        );
        let hole_err = verify_attribution_journals_full_range(std::slice::from_ref(&j_hole), 5, 8)
            .expect_err("missing internal frame 6 MUST fail closed");
        assert!(hole_err.contains("6..=6"), "unexpected error: {hole_err}");
        let j_full = write_journal(
            "full.jsonl",
            1,
            Some("shinst_r28"),
            &[
                (5, "DDD-head|"),
                (6, "DDD-middle|"),
                (7, "DDD-final"),
                (8, "END_RPC"),
            ],
        );
        assert_eq!(
            verify_attribution_journals_full_range(std::slice::from_ref(&j_full), 5, 8)
                .expect("intact range"),
            4
        );
        let j_oob_9 = write_journal(
            "oob9.jsonl",
            1,
            Some("shinst_r28"),
            &[
                (5, "DDD-head|"),
                (6, "DDD-middle|"),
                (7, "DDD-final"),
                (8, "END_RPC"),
                (9, "after-authoritative-exit"),
            ],
        );
        let oob9_err = verify_attribution_journals_full_range(std::slice::from_ref(&j_oob_9), 5, 8)
            .expect_err("R29-05: frame 9 > exit watermark 8 MUST fail closed");
        assert!(
            oob9_err.contains("out-of-bounds") && oob9_err.contains("9"),
            "unexpected oob9 error: {oob9_err}"
        );
        let mut bounded_pass2 =
            AttributionJournalKWayStream::open_bounded(std::slice::from_ref(&j_oob_9), 4, Some(8))
                .expect("open bounded");
        for expected in 5..=8u64 {
            match bounded_pass2.next_frame().expect("in-bounds frame") {
                ReplayPopOutcome::Frame(f) => assert_eq!(f.seq(), Some(expected)),
                ReplayPopOutcome::Exhausted => panic!("expected frame {expected}"),
            }
        }
        assert!(
            bounded_pass2.next_frame().is_err(),
            "R29-05: Pass-2 bounded stream MUST ALSO reject frame 9 > 8!"
        );

        // 5. R28-04: Unsupported journal version (987) MUST be rejected everywhere!
        let j_v987 = write_journal("v987.jsonl", 987, Some("shinst_r28"), &[(5, "FOREIGN|")]);
        assert!(
            inspect_attribution_journal(&j_v987).is_none(),
            "R28-04: version 987 MUST be rejected by inspect_attribution_journal"
        );
        assert!(
            AttributionJournalKWayStream::open(std::slice::from_ref(&j_v987), 4).is_err(),
            "R28-04: version 987 MUST be rejected by AttributionJournalKWayStream"
        );

        // 6. R30-01: Pass-2 `RequiredFrameDigestCheck` rejects unmodified tampered journal even
        //    when the conflicting frame (333) is no longer in the live ring, AND rejects journal-
        //    only disputed digests without live-ring authority while accepting authoritative live-
        //    ring frames or clean non-disputed replacements!
        let good_333 = orbit_shim::ShimFrame::StdoutLine {
            line: part_texts[328].clone(),
            seq: Some(333),
        };
        let bad_333 = orbit_shim::ShimFrame::StdoutLine {
            line: "DIFFBAD|".into(),
            seq: Some(333),
        };
        let exp_333_hex = sha256_hex(&shim_frame_sha256(&good_333));
        let bad_333_hex = sha256_hex(&shim_frame_sha256(&bad_333));
        let mut req_auth = HashMap::new();
        req_auth.insert(
            333,
            RequiredFrameDigestCheck {
                expected_sha256: Some(exp_333_hex.clone()),
                rejected_sha256s: vec![bad_333_hex.clone()],
                require_live_ring_if_unconstrained: false,
            },
        );
        // Live ring moved to 359..=614 (frame 333 naturally evicted from live ring!)
        let mut evicted_merger = ReattachJournalRingMerger::from_reattach_state(
            true,
            std::slice::from_ref(&j_conf_333),
            4,
            359,
            614,
        )
        .expect("evicted merger")
        .with_required_frame_digests(req_auth);
        let mut evicted_err = None;
        while evicted_merger.should_pop_before_rx().expect("pop check") {
            match evicted_merger.pop_ready_before_rx() {
                Ok(_) => {}
                Err(e) => {
                    evicted_err = Some(e);
                    break;
                }
            }
        }
        let evicted_err = evicted_err.expect("R30-01: evicted frame 333 with DIFFBAD| MUST fail");
        assert_eq!(evicted_err.seq(), Some(333));
        assert!(evicted_err.is_conflict());
        assert!(evicted_err.live_is_authoritative());

        // Journal-only disputed digest (`expected_sha256 = None`, `rejected_sha256s = [bad_333_hex]`)
        // MUST fail when delivered solely from journal without live-ring authority, and MUST pass
        // when delivered from the authoritative live ring!
        let mut req_disputed = HashMap::new();
        req_disputed.insert(
            333,
            RequiredFrameDigestCheck {
                expected_sha256: None,
                rejected_sha256s: vec![bad_333_hex.clone()],
                require_live_ring_if_unconstrained: false,
            },
        );
        let mut disp_journal_merger = ReattachJournalRingMerger::from_reattach_state(
            true,
            std::slice::from_ref(&j_conf_333),
            4,
            359,
            614,
        )
        .expect("disp journal merger")
        .with_required_frame_digests(req_disputed.clone());
        let mut disp_err = None;
        while disp_journal_merger
            .should_pop_before_rx()
            .expect("disp pop")
        {
            if let Err(e) = disp_journal_merger.pop_ready_before_rx() {
                disp_err = Some(e);
                break;
            }
        }
        let disp_err =
            disp_err.expect("R30-01: disputed journal-only digest MUST NOT self-resolve");
        assert_eq!(disp_err.seq(), Some(333));
        assert!(!disp_err.live_is_authoritative());
        let mut disp_live_merger =
            ReattachJournalRingMerger::from_reattach_state(true, &[], 4, 300, 400)
                .expect("disp live merger")
                .with_required_frame_digests(req_disputed);
        assert!(
            disp_live_merger.accept_ring_frame(bad_333.clone()).is_ok(),
            "R30-01: authoritative same-instance live ring MUST resolve journal-only dispute"
        );

        // 7. R31-01 & R31-03: Unconstrained legacy conflict fails closed unless delivered by live
        //    ring, AND authoritative `expected_sha256` never self-locks against stale `rejected_sha256s`!
        let mut req_unconstrained = HashMap::new();
        req_unconstrained.insert(
            333,
            RequiredFrameDigestCheck {
                expected_sha256: None,
                rejected_sha256s: Vec::new(),
                require_live_ring_if_unconstrained: true,
            },
        );
        let mut unc_journal_merger = ReattachJournalRingMerger::from_reattach_state(
            true,
            std::slice::from_ref(&j_conf_333),
            4,
            359,
            614,
        )
        .expect("unc journal merger")
        .with_required_frame_digests(req_unconstrained.clone());
        let mut unc_err = None;
        while unc_journal_merger.should_pop_before_rx().expect("unc pop") {
            if let Err(e) = unc_journal_merger.pop_ready_before_rx() {
                unc_err = Some(e);
                break;
            }
        }
        assert!(
            unc_err.is_some_and(|e| e.seq() == Some(333) && !e.live_is_authoritative()),
            "R31-01: unconstrained legacy conflict MUST fail closed for journal-only frame"
        );
        let mut unc_live_merger =
            ReattachJournalRingMerger::from_reattach_state(true, &[], 4, 300, 400)
                .expect("unc live merger")
                .with_required_frame_digests(req_unconstrained);
        assert!(
            unc_live_merger.accept_ring_frame(good_333.clone()).is_ok(),
            "R31-01: unconstrained legacy conflict MAY resolve when live ring delivers frame"
        );
        let mut req_self_lock_guard = HashMap::new();
        req_self_lock_guard.insert(
            333,
            RequiredFrameDigestCheck {
                expected_sha256: Some(exp_333_hex.clone()),
                rejected_sha256s: vec![exp_333_hex, bad_333_hex],
                require_live_ring_if_unconstrained: false,
            },
        );
        let mut sl_merger = ReattachJournalRingMerger::from_reattach_state(true, &[], 4, 300, 400)
            .expect("sl merger")
            .with_required_frame_digests(req_self_lock_guard);
        assert!(
            sl_merger.accept_ring_frame(good_333).is_ok(),
            "R31-03: authoritative expected_sha256 MUST NOT self-lock on stale rejected_sha256s"
        );
        assert!(
            sl_merger.accept_ring_frame(bad_333).is_err(),
            "R31-03: mismatched frame MUST still fail authoritative expected_sha256"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn quota_signal_separates_burst_429_entitlement_exhausted_and_auth() {
        let burst = super::classify_provider_quota_signal(
            super::ProviderKind::Codex,
            Some(429),
            "HTTP 429 Too Many Requests: rate limit exceeded, please retry in 15s",
            Some(15),
            None,
        );
        assert_eq!(burst.kind, super::QuotaSignalKind::BurstBackoff);

        let exhausted = super::classify_provider_quota_signal(
            super::ProviderKind::Codex,
            Some(429),
            "usage_limit_reached: You've hit your 5-hour limit",
            None,
            Some(chrono::Utc::now() + chrono::Duration::hours(2)),
        );
        assert_eq!(exhausted.kind, super::QuotaSignalKind::EntitlementExhausted);

        let auth = super::classify_provider_quota_signal(
            super::ProviderKind::ClaudeCode,
            Some(401),
            "HTTP 401 Unauthorized: expired token",
            None,
            None,
        );
        assert_eq!(auth.kind, super::QuotaSignalKind::AuthRequired);
    }

    #[test]
    fn reattach_hydration_never_resurrects_pre_settlement_or_idle_shim_only_turns() {
        // Reproduce exact production bug: 19 historical shim-only DispatchedPromptRecords with
        // `dispatched_after_seq < 4117`, Idle agent (`persisted_status_settled_at_boot = true`),
        // `max_settled_shim_seq = 4117`, `boot_seq = 4117`, `reattach_latest_seq = 4117`.
        // Even if `settled_turn_ids` missed ALL 19 turns, Defense-in-Depth barriers 2 & 3 MUST
        // prune them and refuse boot activation!
        let shim_dispatched: Vec<orbit_shim::DispatchedPromptRecord> = (1..=19u64)
            .map(|i| orbit_shim::DispatchedPromptRecord {
                message_id: format!("m_hist_{i}"),
                turn_id: Some(format!("turn_hist_{i}")),
                dispatched_after_seq: 3000 + i * 50,
            })
            .collect();
        let empty_set = std::collections::HashSet::new();
        let mut seen = super::PromptMessageIdDeduper::default();
        let mut intr = None;
        let mut steers = std::collections::VecDeque::new();
        let mut queued = std::collections::VecDeque::new();

        let mut router = super::hydrate_persisted_deferred_prompts_with_settlement(
            &[],
            &shim_dispatched,
            &[],
            &empty_set,
            &empty_set,
            None,
            4117,
            3900,
            4117,
            true,
            4117,
            &empty_set,
            &mut seen,
            &mut intr,
            &mut steers,
            &mut queued,
        );
        assert!(
            router.pop_ready_at_boot(4117).is_none(),
            "settled agent with zero new frames MUST NEVER resurrect historical shim-only turn"
        );
        assert!(
            !router.has_pending_turns(),
            "dead pre-settlement shim-only turns MUST be pruned so they cannot block pending_turns.front()"
        );

        // Legacy DB (`max_settled_shim_seq == 0`) with `persisted_status_settled_at_boot == true`
        // and `reattach_latest_seq == boot_seq`: STILL MUST NOT resurrect!
        let mut seen_legacy = super::PromptMessageIdDeduper::default();
        let mut router_legacy = super::hydrate_persisted_deferred_prompts_with_settlement(
            &[],
            &shim_dispatched,
            &[],
            &empty_set,
            &empty_set,
            None,
            4117,
            3900,
            4117,
            true,
            0,
            &empty_set,
            &mut seen_legacy,
            &mut intr,
            &mut steers,
            &mut queued,
        );
        assert!(router_legacy.pop_ready_at_boot(4117).is_none());
        assert!(!router_legacy.has_pending_turns());
    }

    #[test]
    fn reattach_hydration_preserves_live_pending_dispatch_deferred_and_unconfirmed_replay() {
        let empty_set = std::collections::HashSet::new();
        let mut intr = None;
        let mut steers = std::collections::VecDeque::new();
        let mut queued = std::collections::VecDeque::new();

        // 1. Crash right after Phase A + stdin write (`dispatched_after_seq == 4117 == max_settled`)
        //    before `StatusChanged(Running)` was saved: `active_pending_dispatch_turn_ids` provides
        //    positive dispatch proof so the brand-new turn DOES resume cleanly at boot!
        let mut active_pending = std::collections::HashSet::new();
        active_pending.insert("turn_brand_new".to_string());
        let shim_dispatched = vec![
            orbit_shim::DispatchedPromptRecord {
                message_id: "m_old".into(),
                turn_id: Some("turn_old".into()),
                dispatched_after_seq: 3500,
            },
            orbit_shim::DispatchedPromptRecord {
                message_id: "m_new".into(),
                turn_id: Some("turn_brand_new".into()),
                dispatched_after_seq: 4117,
            },
        ];
        let mut seen = super::PromptMessageIdDeduper::default();
        let mut router = super::hydrate_persisted_deferred_prompts_with_settlement(
            &[],
            &shim_dispatched,
            &[],
            &empty_set,
            &empty_set,
            None,
            4117,
            3400,
            4117,
            true,
            4117,
            &active_pending,
            &mut seen,
            &mut intr,
            &mut steers,
            &mut queued,
        );
        let popped = router
            .pop_ready_at_boot(4117)
            .expect("genuine pending dispatch at boot_seq MUST resume cleanly (not blocked by pruned turn_old!)");
        assert_eq!(popped.turn_id, "turn_brand_new");

        // 2. Unconfirmed frames still in shim ring (`reattach_latest_seq = 4125 > boot_seq = 4117`)
        //    for a pre-settlement turn: MUST NOT pop at boot, MUST route on frame arrival with
        //    `historical_recovery = true`!
        let mut seen2 = super::PromptMessageIdDeduper::default();
        let mut router2 = super::hydrate_persisted_deferred_prompts_with_settlement(
            &[],
            &[orbit_shim::DispatchedPromptRecord {
                message_id: "m_pre".into(),
                turn_id: Some("turn_pre".into()),
                dispatched_after_seq: 4100,
            }],
            &[],
            &empty_set,
            &empty_set,
            None,
            4117,
            4050,
            4125,
            true,
            4117,
            &empty_set,
            &mut seen2,
            &mut intr,
            &mut steers,
            &mut queued,
        );
        assert!(router2.pop_ready_at_boot(4117).is_none());
        let sw = router2
            .take_turn_for_frame(Some(4120), None)
            .expect("unconfirmed replay frame must still route to turn_pre");
        assert_eq!(sw.prompt.turn_id, "turn_pre");
        assert!(sw.historical_recovery);

        // 3. Settled (`Idle`) agent at `boot_seq = 100` with shim-only `dispatched_after_seq = 100`
        //    (not in settled set, no pending dispatch) and an unrelated notification at seq 101
        //    (`reattach_latest_seq = 101`): MUST route strictly as `historical_recovery = true`
        //    so drivers NEVER synthesize `StatusChanged(Running { old_turn })`!
        let mut seen3 = super::PromptMessageIdDeduper::default();
        let mut router3 = super::hydrate_persisted_deferred_prompts_with_settlement(
            &[],
            &[orbit_shim::DispatchedPromptRecord {
                message_id: "m_idle_100".into(),
                turn_id: Some("turn_idle_100".into()),
                dispatched_after_seq: 100,
            }],
            &[],
            &empty_set,
            &empty_set,
            None,
            100,
            90,
            101,
            true,
            0,
            &empty_set,
            &mut seen3,
            &mut intr,
            &mut steers,
            &mut queued,
        );
        assert!(router3.pop_ready_at_boot(100).is_none());
        let sw3 = router3
            .take_turn_for_frame(Some(101), None)
            .expect("frame 101 routes for attribution");
        assert_eq!(sw3.prompt.turn_id, "turn_idle_100");
        assert!(
            sw3.historical_recovery,
            "unrelated notification on Idle agent without pending dispatch MUST NOT trigger live Running"
        );
    }
}
