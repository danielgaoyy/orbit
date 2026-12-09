//! Per-physical-shim JSON-RPC request ID watermarks, durable RPC bindings, and control op registry.

use std::collections::HashMap;
use std::sync::Arc;

use tokio::sync::mpsc;

use super::control_ops::{control_write_idempotency_key, write_control_to_shim_idempotent};
use super::types::{
    AcpRpcResponseMatch, ControlItemMeta, ControlOpDispatchClaim, ControlOpSettleOutcome,
    ControlOpWireKind, ControlSettlementHandoff, DriverEvent, PersistedControlOpItem,
    PersistedRpcBinding, RpcBindingKind, RpcId, SessionLaunchConfig, classify_acp_rpc_response,
};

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

/// Outcome returned by [`SessionRpcRegistry::resume_persisted_control_op_item`] so callers
/// (especially [`super::control_ops::reconcile_reattach_control_ops`]) can distinguish clean
/// completion from transient claim/write-ack failures that MUST schedule a retry rather than
/// stranding the persisted control op.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ControlResumeStepOutcome {
    /// Control step was claimed & written, superseded/non-claimable, or definitely failed and
    /// settled as `'write_failed'`.
    Completed,
    /// Transient store error on `claim_control_op_item_for_dispatch` or `ShimError::WriteAckTimedOut`
    /// left the operation pending; caller MUST retry reconciliation.
    NeedsRetry,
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

    pub(super) fn register_control_op_item(&mut self, item: &PersistedControlOpItem) {
        if item.rpc_key.is_empty() {
            return;
        }
        self.control_rpcs.insert(item.rpc_key.clone());
        if !item.target_field.is_empty() {
            self.control_target_fields
                .insert(item.rpc_key.clone(), item.target_field.clone());
        }
        self.control_item_meta.insert(
            item.rpc_key.clone(),
            ControlItemMeta {
                op_id: item.op_id.clone(),
                sub_index: item.sub_index,
                target_field: item.target_field.clone(),
                target_value: item.target_value.clone(),
            },
        );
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
    ) -> ControlResumeStepOutcome {
        let mut current = item.clone();
        let mut allow_resend = allow_dispatched_resend;
        loop {
            if current.request_payload.trim().is_empty() {
                return ControlResumeStepOutcome::Completed;
            }
            match self
                .claim_control_op_item_for_dispatch(&current.op_id, current.sub_index, allow_resend)
                .await
            {
                Ok(ControlOpDispatchClaim::Claimed) => break,
                Ok(ControlOpDispatchClaim::NotClaimable) => {
                    return ControlResumeStepOutcome::Completed;
                }
                Ok(ControlOpDispatchClaim::Superseded {
                    next_reserved_item, ..
                }) => {
                    self.remove_control_rpc_local(&current.rpc_key);
                    if let Some(next) = next_reserved_item {
                        current = *next;
                        allow_resend = false;
                        continue;
                    }
                    return ControlResumeStepOutcome::Completed;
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
                    return ControlResumeStepOutcome::NeedsRetry;
                }
            }
        }
        self.register_control_op_item(&current);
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
            let is_timeout = matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_));
            let msg = format!("failed to resume {} to shim stdin: {err}", current.method);
            if !is_timeout {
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
            if is_timeout {
                return ControlResumeStepOutcome::NeedsRetry;
            }
        }
        ControlResumeStepOutcome::Completed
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
        self.control_item_meta.remove(rpc_key);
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
            self.control_item_meta.remove(rpc_key);
            self.mark_rpc_resolved(rpc_key, frame_seq).await;
            return true;
        }
        false
    }

    pub fn remove_control_rpc_local(&mut self, rpc_key: &str) -> bool {
        self.control_target_fields.remove(rpc_key);
        self.control_item_meta.remove(rpc_key);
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
