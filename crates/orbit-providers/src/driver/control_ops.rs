//! Durable runtime control operation batching, online/detached settlement, and reattach reconciliation.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::AtomicU64;

use orbit_protocol::SessionMode;
use tokio::sync::mpsc;

use super::receipts::{
    ControlAppliedFields, ControlCommandOutcome, ControlCommandReceipt, ControlPersistedFields,
};
use super::rpc_registry::{ControlResumeStepOutcome, SessionRpcRegistry};
use super::types::{
    ControlOpDispatchClaim, ControlSettlementHandoff, DriverEvent, FailedControlSettlement,
    PersistedControlOpItem, emit_shim_frame_boundary,
};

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

fn truncate_error_detail(raw: &str, max_chars: usize) -> String {
    let trimmed = raw.trim();
    if trimmed.chars().count() <= max_chars {
        return trimmed.to_string();
    }
    let mut out: String = trimmed.chars().take(max_chars).collect();
    out.push('…');
    out
}

fn extract_jsonrpc_error_detail(err_val: &serde_json::Value) -> Option<String> {
    let data = err_val.get("data").filter(|v| !v.is_null())?;
    match data {
        serde_json::Value::String(s) => {
            let trimmed = s.trim();
            (!trimmed.is_empty()).then(|| truncate_error_detail(trimmed, 240))
        }
        serde_json::Value::Object(map) => {
            for key in ["details", "detail", "reason", "error", "message"] {
                if let Some(s) = map.get(key).and_then(|v| v.as_str()) {
                    let trimmed = s.trim();
                    if !trimmed.is_empty() {
                        return Some(truncate_error_detail(trimmed, 240));
                    }
                }
            }
            if map.is_empty() {
                None
            } else {
                Some(truncate_error_detail(&data.to_string(), 240))
            }
        }
        other => {
            let rendered = other.to_string();
            let trimmed = rendered.trim();
            (!trimmed.is_empty()).then(|| truncate_error_detail(trimmed, 240))
        }
    }
}

/// Formats a JSON-RPC 2.0 `error` object returned by a peer for a control RPC (`R37-01`),
/// preserving structured `error.data.details` (e.g. Hermes ACP rejection reasons) when present.
pub fn format_jsonrpc_control_error(method: &str, err_val: &serde_json::Value) -> String {
    let code = err_val.get("code").and_then(|v| v.as_i64());
    let msg = err_val
        .get("message")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .unwrap_or_else(|| err_val.to_string());
    let combined = match extract_jsonrpc_error_detail(err_val) {
        Some(detail)
            if !msg
                .to_ascii_lowercase()
                .contains(&detail.to_ascii_lowercase()) =>
        {
            format!("{msg}: {detail}")
        }
        _ => msg,
    };
    match code {
        Some(c) => format!("{method} rejected ({c}): {combined}"),
        None => format!("{method} rejected: {combined}"),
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

/// Planned control step built by a provider's runtime settings starter (`start_*_runtime_settings`)
/// before atomic SQLite reservation and dispatch via [`submit_planned_control_batch`].
pub(crate) struct PlannedControlStep<E> {
    pub(crate) method: String,
    pub(crate) target_field: &'static str,
    pub(crate) target_value: String,
    pub(crate) payload_template: String,
    pub(crate) effect: E,
}

/// Persists and dispatches a planned batch of runtime settings updates across ACP, Claude, Pi,
/// and Antigravity — handling empty/local-only completion, atomic batch persistence, acked
/// `PendingControlBatch` dispatch, and fire-and-forget test fallback in one shared routine.
///
/// Returns `true` when the caller should apply any trailing local-only state updates (i.e. when
/// `planned` was empty or fire-and-forget writes all succeeded).
#[allow(clippy::too_many_arguments)]
pub(crate) async fn submit_planned_control_batch<E, FFApply>(
    provider_label: &str,
    wire_kind: super::types::ControlOpWireKind,
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    next_rpc_id: &mut i64,
    rpc_registry: &mut SessionRpcRegistry,
    pending_control_batches: &mut HashMap<String, PendingControlBatch<E>>,
    planned: Vec<PlannedControlStep<E>>,
    ack: Option<ControlCommandReceipt>,
    local_only_mode: Option<SessionMode>,
    local_only_flag: bool,
    emit_ff_write_error_notice: bool,
    mut apply_ff_effect: FFApply,
) -> bool
where
    FFApply: FnMut(&str, E),
{
    if planned.is_empty() {
        if let Some(tx) = ack {
            tx.send(ControlCommandOutcome::applied_local_only());
        }
        return true;
    }

    let op_items: Vec<(&str, &str, &str, &str)> = planned
        .iter()
        .map(|s| {
            (
                s.method.as_str(),
                s.target_field,
                s.target_value.as_str(),
                s.payload_template.as_str(),
            )
        })
        .collect();
    let allocated = match rpc_registry
        .allocate_and_persist_control_op_batch_with_payloads(
            next_rpc_id,
            ack.as_ref().map(|a| a.op_id()),
            wire_kind,
            &op_items,
        )
        .await
    {
        Ok(ids) => ids,
        Err(err) => {
            let _ = evt_tx
                .send(DriverEvent::Notice {
                    level: "warning".into(),
                    message: format!("Failed to persist {provider_label} control RPC batch: {err}"),
                })
                .await;
            if let Some(tx) = ack {
                tx.send(ControlCommandOutcome::Rejected { error: err });
            }
            return false;
        }
    };

    if let Some(tx) = ack {
        let steps: VecDeque<PendingControlStep<E>> = allocated
            .into_iter()
            .zip(planned)
            .enumerate()
            .map(|(idx, ((id, key, req_line), step))| PendingControlStep {
                sub_index: idx as i64,
                rpc_id: id,
                rpc_key: key,
                method: step.method,
                target_field: step.target_field.to_string(),
                req_line,
                effect: step.effect,
            })
            .collect();
        dispatch_control_batch_first_step(
            provider_label,
            shim,
            evt_tx,
            rpc_registry,
            pending_control_batches,
            steps,
            tx,
            local_only_mode,
            local_only_flag,
        )
        .await;
        return false;
    }

    for (idx, ((_id, key, req_line), step)) in allocated.iter().zip(planned).enumerate() {
        if let Err(err) = write_control_to_shim(shim, req_line.clone()).await {
            if !matches!(err, orbit_shim::ShimError::WriteAckTimedOut(_)) {
                rpc_registry.rollback_control_rpc(key).await;
            }
            for (_, unsent_key, _) in &allocated[idx + 1..] {
                rpc_registry.rollback_control_rpc(unsent_key).await;
            }
            if emit_ff_write_error_notice {
                let _ = evt_tx
                    .send(DriverEvent::Notice {
                        level: "warning".into(),
                        message: format!("Failed to send {provider_label} {}: {err}", step.method),
                    })
                    .await;
            }
            return false;
        }
        apply_ff_effect(key, step.effect);
    }
    true
}

async fn ack_and_reclaim_control_response(
    shim: &orbit_shim::ShimClient,
    rpc_registry: &mut SessionRpcRegistry,
    key: &str,
) {
    let keys = [key.to_string()];
    if let Ok(true) = shim
        .ack_control_responses_confirmed(&keys, std::time::Duration::from_secs(1))
        .await
    {
        rpc_registry.mark_control_responses_reclaimed(&keys).await;
    }
}

fn send_batch_error_outcome(
    ack: ControlCommandReceipt,
    applied: ControlAppliedFields,
    persisted: ControlPersistedFields,
    error: String,
    transport_failure: bool,
) {
    if applied.is_empty() && !persisted.any() {
        ack.send(ControlCommandOutcome::Rejected { error });
    } else {
        ack.send(ControlCommandOutcome::PartialDelivery {
            error,
            applied,
            persisted,
            transport_failure,
        });
    }
}

#[allow(clippy::too_many_arguments)]
async fn persist_and_record_failed_settlement(
    evt_tx: &mpsc::Sender<DriverEvent>,
    rpc_registry: &mut SessionRpcRegistry,
    failed_control_settlements: &mut Vec<FailedControlSettlement>,
    pending_frame_boundary: &mut Option<u64>,
    op_id: String,
    sub_index: i64,
    rpc_key: String,
    target_field: String,
    target_value: String,
    status: &str,
    error_message: String,
    frame_seq: Option<u64>,
    settle_err: String,
) {
    *pending_frame_boundary = None;
    rpc_registry
        .persist_control_settlement_handoff(ControlSettlementHandoff {
            op_id: op_id.clone(),
            sub_index,
            rpc_key: rpc_key.clone(),
            frame_seq: frame_seq.unwrap_or(0),
            target_field: target_field.clone(),
            target_value: target_value.clone(),
            status: status.to_string(),
            error_message: error_message.clone(),
        })
        .await;
    let is_first = record_failed_control_settlement(
        failed_control_settlements,
        FailedControlSettlement {
            op_id: op_id.clone(),
            sub_index,
            rpc_key: rpc_key.clone(),
            target_field,
            target_value,
            status: status.to_string(),
            error_message,
            frame_seq,
        },
    );
    if is_first {
        let _ = evt_tx
            .send(DriverEvent::ControlSettlementFailed {
                op_id,
                rpc_key,
                frame_seq: frame_seq.unwrap_or(0),
                error: settle_err,
            })
            .await;
    }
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
                persist_and_record_failed_settlement(
                    evt_tx,
                    rpc_registry,
                    failed_control_settlements,
                    pending_frame_boundary,
                    batch.op_id.clone(),
                    batch.current.sub_index,
                    key,
                    batch.current.target_field.clone(),
                    cached_meta.target_value,
                    "rejected",
                    err_msg.clone(),
                    frame_seq,
                    settle_err.clone(),
                )
                .await;
                let combined_err =
                    format!("{err_msg} (additionally failed to persist rejection: {settle_err})");
                send_batch_error_outcome(
                    batch.ack,
                    batch.applied,
                    batch.persisted,
                    combined_err,
                    false,
                );
                return OnlineControlBatchOutcome {
                    settled_ok: false,
                    completed_local_only: None,
                };
            }
            Ok(outcome_opt) => {
                ack_and_reclaim_control_response(shim, rpc_registry, &key).await;
                if outcome_opt.is_some() {
                    rpc_registry.remove_control_rpc_local(&key);
                    for rem in &batch.remaining {
                        rpc_registry.remove_control_rpc_local(&rem.rpc_key);
                    }
                } else {
                    let _ = rpc_registry.consume_control_rpc(&key, frame_seq).await;
                    for rem in &batch.remaining {
                        rpc_registry.rollback_control_rpc(&rem.rpc_key).await;
                    }
                }
                if emit_rejection_notice && !batch.ack.has_live_waiter() {
                    let _ = evt_tx
                        .send(DriverEvent::Notice {
                            level: "warning".into(),
                            message: format!("{provider_label} control RPC rejected: {err_msg}"),
                        })
                        .await;
                }
                send_batch_error_outcome(batch.ack, batch.applied, batch.persisted, err_msg, false);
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
            persist_and_record_failed_settlement(
                evt_tx,
                rpc_registry,
                failed_control_settlements,
                pending_frame_boundary,
                batch.op_id.clone(),
                batch.current.sub_index,
                key,
                batch.current.target_field.clone(),
                cached_meta.target_value,
                "applied",
                String::new(),
                frame_seq,
                settle_err.clone(),
            )
            .await;
            let err_out = format!(
                "failed to persist control settlement for {}: {settle_err}",
                batch.current.method
            );
            send_batch_error_outcome(batch.ack, batch.applied, batch.persisted, err_out, false);
            OnlineControlBatchOutcome {
                settled_ok: false,
                completed_local_only: None,
            }
        }
        Ok(outcome_opt) => {
            ack_and_reclaim_control_response(shim, rpc_registry, &key).await;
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
                                for rem in &batch.remaining {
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
                            send_batch_error_outcome(
                                batch.ack,
                                batch.applied,
                                batch.persisted,
                                msg,
                                true,
                            );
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
                        for rem in &batch.remaining {
                            rpc_registry.remove_control_rpc_local(&rem.rpc_key);
                        }
                        send_batch_error_outcome(
                            batch.ack,
                            batch.applied,
                            batch.persisted,
                            msg,
                            false,
                        );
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
                        for rem in &batch.remaining {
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
                        send_batch_error_outcome(
                            batch.ack,
                            batch.applied,
                            batch.persisted,
                            msg,
                            false,
                        );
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
                send_batch_error_outcome(batch.ack, batch.applied, batch.persisted, msg, false);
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
    apply_field: FApplyField,
) -> bool
where
    FApplyField: FnMut(&str, &str) -> Option<SessionMode>,
{
    let (settled_ok, _) = settle_detached_control_rpc_inner(
        shim,
        evt_tx,
        rpc_registry,
        failed_control_settlements,
        pending_frame_boundary,
        can_resume_now,
        key,
        response_error,
        apply_field,
    )
    .await;
    settled_ok
}

#[allow(clippy::too_many_arguments)]
async fn settle_detached_control_rpc_inner<FApplyField>(
    shim: &orbit_shim::ShimClient,
    evt_tx: &mpsc::Sender<DriverEvent>,
    rpc_registry: &mut SessionRpcRegistry,
    failed_control_settlements: &mut Vec<FailedControlSettlement>,
    pending_frame_boundary: &mut Option<u64>,
    can_resume_now: bool,
    key: &str,
    response_error: Option<String>,
    mut apply_field: FApplyField,
) -> (bool, bool)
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
            persist_and_record_failed_settlement(
                evt_tx,
                rpc_registry,
                failed_control_settlements,
                pending_frame_boundary,
                cached_meta.op_id,
                cached_meta.sub_index,
                key.to_string(),
                cached_meta.target_field,
                cached_meta.target_value,
                status,
                err_msg,
                frame_seq,
                settle_err,
            )
            .await;
            (false, false)
        }
        Ok(Some(outcome)) => {
            ack_and_reclaim_control_response(shim, rpc_registry, key).await;
            rpc_registry.remove_control_rpc_local(key);
            let mut resume_needs_retry = false;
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
                if can_resume_now
                    && let Some(ref next_item) = outcome.next_reserved_item
                    && rpc_registry
                        .resume_persisted_control_op_item(shim, evt_tx, next_item, false, frame_seq)
                        .await
                        == ControlResumeStepOutcome::NeedsRetry
                {
                    resume_needs_retry = true;
                }
            }
            (true, resume_needs_retry)
        }
        Ok(None) => {
            ack_and_reclaim_control_response(shim, rpc_registry, key).await;
            let _ = rpc_registry.consume_control_rpc(key, frame_seq).await;
            (true, false)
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
                ack_and_reclaim_control_response(shim, rpc_registry, &entry.rpc_key).await;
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
                rpc_registry.register_control_op_item(item);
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
                                    let (_, resume_needs_retry) =
                                        settle_detached_control_rpc_inner(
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
                                    if resume_needs_retry {
                                        needs_retry = true;
                                    }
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
                                        if rpc_registry
                                            .resume_persisted_control_op_item(
                                                shim, evt_tx, &item, true, frame_seq,
                                            )
                                            .await
                                            == ControlResumeStepOutcome::NeedsRetry
                                        {
                                            needs_retry = true;
                                        }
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
                if rpc_registry
                    .resume_persisted_control_op_item(shim, evt_tx, &item, false, frame_seq)
                    .await
                    == ControlResumeStepOutcome::NeedsRetry
                {
                    needs_retry = true;
                }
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
        for rem in &batch.remaining {
            rpc_registry.remove_control_rpc_local(&rem.rpc_key);
        }
        send_batch_error_outcome(batch.ack, batch.applied, batch.persisted, err_msg, true);
    }
    let exit_msg = format!(
        "driver exited before acknowledging pending control operation (exit_code={code:?})"
    );
    let _ = rpc_registry
        .fail_pending_control_ops_on_exit_excluding(&excluded_keys, &exit_msg, frame_seq)
        .await;
}
