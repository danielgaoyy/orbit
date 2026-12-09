//! Shim JSON-RPC bindings, monotonic RPC ID watermarks, durable control ops, and sealed handoff logs.

use std::path::Path;

use chrono::Utc;
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::{OrbitStore, StoreError};

/// Persisted outbound JSON-RPC binding scoped strictly to `(agent_id, shim_generation_id,
/// shim_instance_id, rpc_key)` (`R34-01`). Retained throughout active turn execution and while
/// any unrecovered frame gap covers the turn/generation, and pruned once `confirmed_shim_cursor`
/// advances past `resolved_at_shim_seq`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredShimRpcBinding {
    pub agent_id: String,
    pub shim_generation_id: String,
    pub shim_instance_id: String,
    pub rpc_key: String,
    pub rpc_id_num: i64,
    /// `"prompt"` or `"control"`.
    pub kind: String,
    pub turn_id: String,
    pub method: String,
    pub resolved_at_shim_seq: u64,
}

/// Persisted durable control-operation sub-item scoped by `(op_id, sub_index)` and bound to a
/// physical shim RPC (`R37-01` / `R37-02`). Enables caller-independent settlement and cross-restart
/// reconciliation by `op_id` whenever a control RPC completes (or fails) after caller timeout.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredShimControlOperationItem {
    pub op_id: String,
    pub sub_index: i64,
    pub agent_id: String,
    pub shim_generation_id: String,
    pub shim_instance_id: String,
    pub rpc_key: String,
    pub rpc_id_num: i64,
    pub method: String,
    /// `"mode"` | `"model"` | `"effort"` | `"fast_mode"` | `"config_option"`.
    pub target_field: String,
    /// Serialized target value (JSON for `mode`/`effort`, raw string for `model`, `"true"`/`"false"` for `fast_mode`).
    pub target_value: String,
    /// Complete wire request JSON line stamped with the reserved monotonic request ID so a
    /// restarted daemon can resume still-`reserved` batch steps deterministically (`R38-03`).
    #[serde(default)]
    pub request_payload: String,
    /// `"reserved"` | `"dispatched"` | `"applied"` | `"rejected"` | `"write_failed"` | `"cancelled"`.
    pub status: String,
    pub error_message: String,
    pub resolved_at_shim_seq: u64,
}

/// Input specification for one sub-item in an atomic runtime control operation batch (`R38-01`/`R38-03`).
#[derive(Debug, Clone, Copy)]
pub struct ControlOpBatchItem<'a> {
    /// `"prompt"` | `"control"` | `"control_pi"` | `"control_claude"`.
    pub kind: &'a str,
    pub turn_id: &'a str,
    pub method: &'a str,
    pub target_field: &'a str,
    pub target_value: &'a str,
    /// JSON object template without `"id"` / `"request_id"`, stamped atomically with the reserved
    /// monotonic ID inside the same `IMMEDIATE` transaction.
    pub wire_template_json: &'a str,
}

/// Atomic settlement outcome returned by [`OrbitStore::settle_shim_control_op_item`] (`R38-02`/`R38-03`/`R38-04`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlOpSettleOutcome {
    pub item: StoredShimControlOperationItem,
    /// `true` iff `status == "applied"` AND this item was NOT superseded by a strictly newer
    /// applied operation (`rpc_id_num > item.rpc_id_num`) for the same `(agent_id, target_field)`.
    pub applied_to_agent: bool,
    /// When `status == "applied"`, the next still-`reserved` sub-item of the same `op_id` ready
    /// for deduplicated continuation across both online execution and cold reattach (`R38-03`).
    pub next_reserved_item: Option<StoredShimControlOperationItem>,
}

/// Canonical error-message prefix applied when a pre-reserved control sub-item is atomically
/// cancelled before physical dispatch because a strictly newer control operation on the same
/// `(agent_id, shim_generation_id, shim_instance_id, target_field)` is already `'dispatched'` or
/// `'applied'` (`R39-01`).
pub const CONTROL_OP_SUPERSEDED_PREFIX: &str = "superseded by newer control operation ";

/// Atomic pre-dispatch claim result returned by
/// [`OrbitStore::claim_shim_control_op_item_for_dispatch`] (`R39-01` / `R39-02`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ControlOpDispatchClaim {
    /// Atomically claimed for physical dispatch to `shim.stdin`.
    Claimed,
    /// Item was not in a claimable state (already settled or already dispatched).
    NotClaimable,
    /// Atomically cancelled inside the SAME `IMMEDIATE` transaction because a strictly newer
    /// operation on the same field already entered physical dispatch or applied (`R39-01`).
    Superseded {
        newer_op_id: String,
        reason: String,
        next_reserved_item: Option<Box<StoredShimControlOperationItem>>,
    },
}

/// Durable `0600` peer-confirmed control settlement handoff record persisted strictly alongside
/// `<db_path>.control-settlement.jsonl` whenever a real peer control response (`applied` or
/// `rejected`) fails its SQLite settlement transaction (`R39-04`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DurableControlSettlementRecord {
    pub version: u32,
    pub agent_id: String,
    pub shim_generation_id: String,
    pub shim_instance_id: String,
    pub op_id: String,
    pub sub_index: i64,
    pub rpc_key: String,
    pub frame_seq: u64,
    pub target_field: String,
    pub target_value: String,
    pub status: String,
    pub error_message: String,
}

/// Fail-closed inspection result of all `R39-04` / `R40-05` DB-bound control settlement handoff
/// files (`<db_path>.control-settlement.jsonl` plus any `.spill-*.jsonl` overflow files).
/// When `had_io_error == true`, callers MUST pause dead-instance `write_failed` cleanup so an
/// unreadable handoff file can NEVER cause a false terminal failure or overwrite.
#[derive(Debug, Clone, Default)]
pub struct ControlHandoffInspection {
    pub records: Vec<DurableControlSettlementRecord>,
    pub had_io_error: bool,
}

/// Replay summary returned by [`OrbitStore::replay_control_settlement_handoff_report`] (`R40-05`).
#[derive(Debug, Clone, Default)]
pub struct ControlHandoffReplayReport {
    pub settled_count: usize,
    pub updated_agents: Vec<String>,
    pub had_io_error: bool,
}

/// Computes the canonical aggregate status across all sub-items of a runtime control operation
/// (`R38-03` / `R38-05`).
pub fn compute_control_op_aggregate_status(
    items: &[StoredShimControlOperationItem],
) -> &'static str {
    if items.is_empty() {
        return "not_found";
    }
    if items.iter().any(|i| i.status == "dispatched") {
        return "dispatched";
    }
    if items.iter().any(|i| i.status == "reserved") {
        return "reserved";
    }
    if items.iter().all(|i| i.status == "applied") {
        return "applied";
    }
    if items.iter().any(|i| i.status == "applied") {
        return "partially_applied";
    }
    if items.iter().any(|i| i.status == "rejected") {
        return "rejected";
    }
    if items.iter().any(|i| i.status == "write_failed") {
        return "write_failed";
    }
    "cancelled"
}

impl OrbitStore {
    fn compute_next_rpc_id_in_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
    ) -> Result<i64, StoreError> {
        let existing_wm: Option<i64> = tx
            .query_row(
                "SELECT next_rpc_id FROM shim_rpc_id_watermarks
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3",
                params![agent_id, shim_generation_id, shim_instance_id],
                |r| r.get(0),
            )
            .optional()?;
        let max_binding: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(rpc_id_num), 0) FROM shim_rpc_bindings
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3",
                params![agent_id, shim_generation_id, shim_instance_id],
                |r| r.get(0),
            )
            .unwrap_or(0);
        Ok(min_id
            .max(1)
            .max(existing_wm.unwrap_or(1))
            .max(max_binding.saturating_add(1)))
    }
    /// Reads the durable monotonic next JSON-RPC request ID watermark scoped strictly to
    /// `(agent_id, shim_generation_id, shim_instance_id)` (`R35-01`). Returns `None` on pre-R35
    /// databases that have not yet persisted a watermark for this physical shim instance.
    pub fn get_shim_rpc_id_watermark(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Option<i64> {
        let conn = self.read_conn().ok()?;
        conn.query_row(
            "SELECT next_rpc_id FROM shim_rpc_id_watermarks
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3",
            params![agent_id, shim_generation_id, shim_instance_id],
            |r| r.get::<_, i64>(0),
        )
        .optional()
        .ok()
        .flatten()
    }
    /// Atomically reserves the next strictly monotonic JSON-RPC request ID (`>= min_id`,
    /// `>= persisted_watermark`, `> max(shim_rpc_bindings.rpc_id_num)`) and advances
    /// `shim_rpc_id_watermarks.next_rpc_id` BEFORE writing a non-bound handshake request to shim
    /// stdin (`R35-01`). Never decremented when settled `shim_rpc_bindings` are pruned.
    pub fn reserve_shim_rpc_id(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
    ) -> Result<i64, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let allocated = Self::compute_next_rpc_id_in_tx(
            &tx,
            agent_id,
            shim_generation_id,
            shim_instance_id,
            min_id,
        )?;
        let next_wm = allocated.saturating_add(1);
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO shim_rpc_id_watermarks (
                agent_id, shim_generation_id, shim_instance_id, next_rpc_id, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(agent_id, shim_generation_id, shim_instance_id) DO UPDATE SET
                next_rpc_id = MAX(shim_rpc_id_watermarks.next_rpc_id, excluded.next_rpc_id),
                updated_at = excluded.updated_at",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                next_wm,
                now_str,
            ],
        )?;
        tx.commit()?;
        Ok(allocated)
    }
    /// Atomically reserves the next strictly monotonic JSON-RPC request ID, inserts its durable
    /// `shim_rpc_bindings` row (`kind = "prompt"` or `"control"`), and advances
    /// `shim_rpc_id_watermarks` inside ONE SQLite transaction BEFORE writing to shim stdin
    /// (`R35-01` / `R35-02`). If the binding insert is rejected (e.g., DB error or SQLite trigger),
    /// the entire transaction rolls back and returns `Err`.
    #[allow(clippy::too_many_arguments)]
    pub fn reserve_and_persist_shim_rpc_binding(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        kind: &str,
        turn_id: &str,
        method: &str,
    ) -> Result<i64, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let allocated = Self::compute_next_rpc_id_in_tx(
            &tx,
            agent_id,
            shim_generation_id,
            shim_instance_id,
            min_id,
        )?;
        let rpc_key = format!("n:{allocated}");
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO shim_rpc_bindings (
                agent_id, shim_generation_id, shim_instance_id, rpc_key, rpc_id_num,
                kind, turn_id, method, resolved_at_shim_seq, created_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 0, ?9)
             ON CONFLICT(agent_id, shim_generation_id, shim_instance_id, rpc_key) DO UPDATE SET
                rpc_id_num = excluded.rpc_id_num,
                kind = excluded.kind,
                turn_id = CASE WHEN excluded.turn_id != '' THEN excluded.turn_id ELSE shim_rpc_bindings.turn_id END,
                method = CASE WHEN excluded.method != '' THEN excluded.method ELSE shim_rpc_bindings.method END",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                rpc_key,
                allocated,
                kind,
                turn_id,
                method,
                now_str,
            ],
        )?;
        let next_wm = allocated.saturating_add(1);
        tx.execute(
            "INSERT INTO shim_rpc_id_watermarks (
                agent_id, shim_generation_id, shim_instance_id, next_rpc_id, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(agent_id, shim_generation_id, shim_instance_id) DO UPDATE SET
                next_rpc_id = MAX(shim_rpc_id_watermarks.next_rpc_id, excluded.next_rpc_id),
                updated_at = excluded.updated_at",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                next_wm,
                now_str,
            ],
        )?;
        tx.commit()?;
        Ok(allocated)
    }
    /// Atomically reserves contiguous strictly monotonic JSON-RPC request IDs, inserts ALL
    /// requested `shim_rpc_bindings` rows (`(kind, turn_id, method)`), and advances
    /// `shim_rpc_id_watermarks` inside ONE SQLite transaction BEFORE writing ANY bytes to shim
    /// stdin (`R36-02`). If ANY item in the batch is rejected (e.g., DB error or SQLite trigger on
    /// the 1st or N-th sub-operation), the entire transaction rolls back: 0 rows are inserted,
    /// `shim_rpc_id_watermarks` stays unchanged, and the exact underlying `StoreError` is returned.
    pub fn reserve_and_persist_shim_rpc_bindings_batch(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        items: &[(&str, &str, &str)],
    ) -> Result<Vec<i64>, StoreError> {
        let wrapped: Vec<(&str, &str, &str, &str, &str)> =
            items.iter().map(|(k, t, m)| (*k, *t, *m, "", "")).collect();
        self.reserve_and_persist_control_op_batch(
            agent_id,
            shim_generation_id,
            shim_instance_id,
            min_id,
            None,
            &wrapped,
        )
    }
    /// Atomically reserves contiguous strictly monotonic JSON-RPC / control request IDs, inserts
    /// ALL `shim_rpc_bindings` rows, optionally records ALL `shim_control_operations` rows under
    /// `op_id` (`status = 'reserved'` with stamped `request_payload` for crash-safe resumption),
    /// and advances `shim_rpc_id_watermarks` inside ONE `IMMEDIATE` SQLite transaction BEFORE
    /// writing ANY bytes to shim stdin (`R36-02` / `R37-01` / `R37-02` / `R38-01` / `R38-03`).
    pub fn reserve_and_persist_control_op_batch(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        op_id: Option<&str>,
        items: &[(&str, &str, &str, &str, &str)],
    ) -> Result<Vec<i64>, StoreError> {
        let wrapped: Vec<ControlOpBatchItem<'_>> = items
            .iter()
            .map(
                |(kind, turn_id, method, target_field, target_value)| ControlOpBatchItem {
                    kind,
                    turn_id,
                    method,
                    target_field,
                    target_value,
                    wire_template_json: "",
                },
            )
            .collect();
        self.reserve_and_persist_control_op_batch_with_payloads(
            agent_id,
            shim_generation_id,
            shim_instance_id,
            min_id,
            op_id,
            &wrapped,
        )
        .map(|rows| rows.into_iter().map(|(id, _, _)| id).collect())
    }
    /// Full batch reservation with canonical stamped `request_payload` persistence (`R38-01` /
    /// `R38-03`). Returns `(allocated_id, rpc_key, stamped_request_payload)` for each item.
    /// Every row persisted into `shim_control_operations` starts in `status = 'reserved'`.
    pub fn reserve_and_persist_control_op_batch_with_payloads(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        min_id: i64,
        op_id: Option<&str>,
        items: &[ControlOpBatchItem<'_>],
    ) -> Result<Vec<(i64, String, String)>, StoreError> {
        if items.is_empty() {
            return Ok(Vec::new());
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let start_id = Self::compute_next_rpc_id_in_tx(
            &tx,
            agent_id,
            shim_generation_id,
            shim_instance_id,
            min_id,
        )?;
        let now_str = Utc::now().to_rfc3339();
        let clean_op_id = op_id.map(str::trim).filter(|s| !s.is_empty());
        let mut out = Vec::with_capacity(items.len());
        for (idx, item) in items.iter().enumerate() {
            let allocated = start_id.saturating_add(idx as i64);
            let (binding_kind, rpc_key, stamped_payload) = match item.kind {
                "control_claude" => {
                    let key = format!("ctrl_{allocated}");
                    let payload = if item.wire_template_json.is_empty() {
                        String::new()
                    } else {
                        let mut val: serde_json::Value =
                            serde_json::from_str(item.wire_template_json)?;
                        if let Some(obj) = val.as_object_mut() {
                            obj.insert(
                                "request_id".to_string(),
                                serde_json::Value::String(key.clone()),
                            );
                        }
                        serde_json::to_string(&val)?
                    };
                    ("control", key, payload)
                }
                "control_pi" => {
                    let key = format!("n:{allocated}");
                    let cmd_id = format!("pi_cmd_{allocated}");
                    let payload = if item.wire_template_json.is_empty() {
                        String::new()
                    } else {
                        let mut val: serde_json::Value =
                            serde_json::from_str(item.wire_template_json)?;
                        if let Some(obj) = val.as_object_mut() {
                            obj.insert("id".to_string(), serde_json::Value::String(cmd_id));
                        }
                        serde_json::to_string(&val)?
                    };
                    ("control", key, payload)
                }
                other => {
                    let key = format!("n:{allocated}");
                    let payload = if item.wire_template_json.is_empty() {
                        String::new()
                    } else {
                        let mut val: serde_json::Value =
                            serde_json::from_str(item.wire_template_json)?;
                        if let Some(obj) = val.as_object_mut() {
                            obj.insert("id".to_string(), serde_json::json!(allocated));
                        }
                        serde_json::to_string(&val)?
                    };
                    (other, key, payload)
                }
            };
            tx.execute(
                "INSERT INTO shim_rpc_bindings (
                    agent_id, shim_generation_id, shim_instance_id, rpc_key, rpc_id_num,
                    kind, turn_id, method, resolved_at_shim_seq, created_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 0, ?9)
                 ON CONFLICT(agent_id, shim_generation_id, shim_instance_id, rpc_key) DO UPDATE SET
                    rpc_id_num = excluded.rpc_id_num,
                    kind = excluded.kind,
                    turn_id = CASE WHEN excluded.turn_id != '' THEN excluded.turn_id ELSE shim_rpc_bindings.turn_id END,
                    method = CASE WHEN excluded.method != '' THEN excluded.method ELSE shim_rpc_bindings.method END",
                params![
                    agent_id,
                    shim_generation_id,
                    shim_instance_id,
                    rpc_key,
                    allocated,
                    binding_kind,
                    item.turn_id,
                    item.method,
                    now_str,
                ],
            )?;
            if let Some(oid) = clean_op_id {
                let op_seq = Self::allocate_next_field_version_tx(&tx)?;
                tx.execute(
                    "INSERT INTO shim_control_operations (
                        op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                        rpc_key, rpc_id_num, op_seq, method, target_field, target_value,
                        request_payload, status, error_message, resolved_at_shim_seq,
                        created_at, updated_at
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, 'reserved', '', 0, ?13, ?13)
                     ON CONFLICT(op_id, sub_index) DO UPDATE SET
                        rpc_key = excluded.rpc_key,
                        rpc_id_num = excluded.rpc_id_num,
                        op_seq = MAX(shim_control_operations.op_seq, excluded.op_seq),
                        method = excluded.method,
                        target_field = excluded.target_field,
                        target_value = excluded.target_value,
                        request_payload = excluded.request_payload,
                        status = 'reserved',
                        error_message = '',
                        updated_at = excluded.updated_at",
                    params![
                        oid,
                        idx as i64,
                        agent_id,
                        shim_generation_id,
                        shim_instance_id,
                        rpc_key,
                        allocated,
                        op_seq,
                        item.method,
                        item.target_field,
                        item.target_value,
                        stamped_payload,
                        now_str,
                    ],
                )?;
            }
            out.push((allocated, rpc_key, stamped_payload));
        }
        let next_wm = start_id.saturating_add(items.len() as i64);
        tx.execute(
            "INSERT INTO shim_rpc_id_watermarks (
                agent_id, shim_generation_id, shim_instance_id, next_rpc_id, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(agent_id, shim_generation_id, shim_instance_id) DO UPDATE SET
                next_rpc_id = MAX(shim_rpc_id_watermarks.next_rpc_id, excluded.next_rpc_id),
                updated_at = excluded.updated_at",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                next_wm,
                now_str,
            ],
        )?;
        tx.commit()?;
        Ok(out)
    }
    /// Atomically claims `(op_id, sub_index)` for physical dispatch to `shim.stdin` inside ONE
    /// `IMMEDIATE` transaction (`R38-03` / `R39-01` / `R39-02`):
    /// - Checks whether any strictly newer control sub-item (`rpc_id_num > item.rpc_id_num`) for
    ///   the SAME `(agent_id, shim_generation_id, shim_instance_id, target_field)` is already
    ///   `'dispatched'` or `'applied'`.
    /// - If superseded: atomically marks `(op_id, sub_index)` `'cancelled'` with
    ///   `"superseded by newer control operation <newer_op_id>"`, deletes its unsent
    ///   `shim_rpc_bindings` row, and returns the next still-`'reserved'` sub-item of `op_id`
    ///   (if any) so later non-superseded fields in the same batch keep advancing.
    /// - Otherwise: transitions `'reserved' -> 'dispatched'` (or re-confirms `'dispatched'` when
    ///   `allow_dispatched_resend == true` after physical shim evidence proved 0 writes).
    pub fn claim_shim_control_op_item_for_dispatch(
        &self,
        op_id: &str,
        sub_index: i64,
        allow_dispatched_resend: bool,
    ) -> Result<ControlOpDispatchClaim, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let row: Option<StoredShimControlOperationItem> = tx
            .query_row(
                "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                        rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                        status, error_message, resolved_at_shim_seq
                 FROM shim_control_operations
                 WHERE op_id = ?1 AND sub_index = ?2
                 LIMIT 1",
                params![op_id, sub_index],
                Self::read_control_op_row,
            )
            .optional()?;
        let Some(item) = row else {
            return Ok(ControlOpDispatchClaim::NotClaimable);
        };
        let claimable =
            item.status == "reserved" || (allow_dispatched_resend && item.status == "dispatched");
        if !claimable {
            return Ok(ControlOpDispatchClaim::NotClaimable);
        }
        let now_str = Utc::now().to_rfc3339();
        if !item.target_field.is_empty() {
            let newer_op: Option<String> = tx
                .query_row(
                    "SELECT op_id FROM shim_control_operations
                     WHERE agent_id = ?1
                       AND shim_generation_id = ?2
                       AND shim_instance_id = ?3
                       AND target_field = ?4
                       AND rpc_id_num > ?5
                       AND status IN ('dispatched', 'applied')
                     ORDER BY rpc_id_num DESC
                     LIMIT 1",
                    params![
                        item.agent_id,
                        item.shim_generation_id,
                        item.shim_instance_id,
                        item.target_field,
                        item.rpc_id_num,
                    ],
                    |r| r.get(0),
                )
                .optional()?;
            if let Some(newer_op_id) = newer_op {
                let reason = format!("{CONTROL_OP_SUPERSEDED_PREFIX}{newer_op_id}");
                tx.execute(
                    "UPDATE shim_control_operations
                     SET status = 'cancelled', error_message = ?3, updated_at = ?4
                     WHERE op_id = ?1 AND sub_index = ?2",
                    params![op_id, sub_index, reason, now_str],
                )?;
                tx.execute(
                    "DELETE FROM shim_rpc_bindings
                     WHERE agent_id = ?1
                       AND shim_generation_id = ?2
                       AND shim_instance_id = ?3
                       AND rpc_key = ?4",
                    params![
                        item.agent_id,
                        item.shim_generation_id,
                        item.shim_instance_id,
                        item.rpc_key,
                    ],
                )?;
                let next_reserved_item = tx
                    .query_row(
                        "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                                rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                                status, error_message, resolved_at_shim_seq
                         FROM shim_control_operations
                         WHERE op_id = ?1
                           AND sub_index > ?2
                           AND status = 'reserved'
                         ORDER BY sub_index ASC
                         LIMIT 1",
                        params![op_id, sub_index],
                        Self::read_control_op_row,
                    )
                    .optional()?;
                tx.commit()?;
                return Ok(ControlOpDispatchClaim::Superseded {
                    newer_op_id,
                    reason,
                    next_reserved_item: next_reserved_item.map(Box::new),
                });
            }
        }
        if item.status == "reserved" {
            let changed = tx.execute(
                "UPDATE shim_control_operations
                 SET status = 'dispatched', updated_at = ?3
                 WHERE op_id = ?1 AND sub_index = ?2 AND status = 'reserved'",
                params![op_id, sub_index, now_str],
            )?;
            tx.commit()?;
            return Ok(if changed > 0 {
                ControlOpDispatchClaim::Claimed
            } else {
                ControlOpDispatchClaim::NotClaimable
            });
        }
        tx.execute(
            "UPDATE shim_control_operations
             SET updated_at = ?3
             WHERE op_id = ?1 AND sub_index = ?2 AND status = 'dispatched'",
            params![op_id, sub_index, now_str],
        )?;
        tx.commit()?;
        Ok(ControlOpDispatchClaim::Claimed)
    }
    /// Atomically transitions a single persisted control sub-item from `'reserved'` to
    /// `'dispatched'` right before writing its `request_payload` to `shim.stdin` (`R38-03`).
    /// Returns `Ok(true)` iff this call claimed the transition (deduplicated at-most-once guard).
    pub fn mark_shim_control_op_item_dispatched(
        &self,
        op_id: &str,
        sub_index: i64,
    ) -> Result<bool, StoreError> {
        Ok(matches!(
            self.claim_shim_control_op_item_for_dispatch(op_id, sub_index, false)?,
            ControlOpDispatchClaim::Claimed
        ))
    }
    fn read_control_op_row(
        r: &rusqlite::Row<'_>,
    ) -> rusqlite::Result<StoredShimControlOperationItem> {
        Ok(StoredShimControlOperationItem {
            op_id: r.get(0)?,
            sub_index: r.get(1)?,
            agent_id: r.get(2)?,
            shim_generation_id: r.get(3)?,
            shim_instance_id: r.get(4)?,
            rpc_key: r.get(5)?,
            rpc_id_num: r.get(6)?,
            method: r.get(7)?,
            target_field: r.get(8)?,
            target_value: r.get(9)?,
            request_payload: r.get(10)?,
            status: r.get(11)?,
            error_message: r.get(12)?,
            resolved_at_shim_seq: r.get::<_, i64>(13)?.max(0) as u64,
        })
    }
    /// Verifies that `(op_id, sub_index)` exists in `shim_control_operations` AND matches the
    /// complete `(agent_id, shim_generation_id, shim_instance_id, rpc_key)` identity tuple
    /// (`R44-02`). Returns `Ok(false)` when `(op_id, sub_index)` is missing or any column differs.
    pub fn verify_control_op_item_binding(
        &self,
        op_id: &str,
        sub_index: i64,
        agent_id: &str,
        shim_generation_id: Option<&str>,
        shim_instance_id: &str,
        rpc_key: &str,
    ) -> Result<bool, StoreError> {
        if op_id.trim().is_empty()
            || sub_index < 0
            || agent_id.trim().is_empty()
            || shim_instance_id.trim().is_empty()
            || rpc_key.trim().is_empty()
            || shim_generation_id.is_some_and(|g| g.trim().is_empty())
        {
            return Ok(false);
        }
        let conn = self.read_conn()?;
        let row: Option<(String, String, String, String)> = conn
            .query_row(
                "SELECT agent_id, shim_generation_id, shim_instance_id, rpc_key
                 FROM shim_control_operations
                 WHERE op_id = ?1 AND sub_index = ?2
                 LIMIT 1",
                params![op_id, sub_index],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        Ok(match row {
            Some((db_aid, db_gen, db_inst, db_rpc)) => {
                db_aid == agent_id
                    && db_inst == shim_instance_id
                    && db_rpc == rpc_key
                    && shim_generation_id.is_none_or(|g| db_gen == g)
            }
            None => false,
        })
    }
    /// Atomically settles a persisted `shim_control_operations` item (`applied` | `rejected` |
    /// `write_failed`) inside ONE `IMMEDIATE` SQLite transaction (`R37-01` / `R37-02` / `R38-02` /
    /// `R38-03` / `R38-04`).
    ///
    /// - On `status == "applied"`: commits confirmed `(target_field, target_value)` onto `agents`
    ///   ONLY when no strictly newer `rpc_id_num` for `(agent_id, target_field)` is already
    ///   `applied` (`R38-02`), and returns the next still-`reserved` sub-item of the same `op_id`
    ///   (if any) for crash-safe continuation (`R38-03`).
    /// - On `status == "rejected"` or `"write_failed"`: atomically transitions ALL subsequent
    ///   still-`reserved` sub-items (`sub_index > item.sub_index`) of the same `op_id` to
    ///   `'cancelled'` and deletes their unsent `shim_rpc_bindings` inside the SAME transaction
    ///   (`R38-03`).
    /// - Any SQLite error rolls back the ENTIRE transaction cleanly (`R38-04`).
    #[allow(clippy::too_many_arguments)]
    pub fn settle_shim_control_op_item(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        status: &str,
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<Option<ControlOpSettleOutcome>, StoreError> {
        self.settle_shim_control_op_item_inner(
            None,
            agent_id,
            shim_generation_id,
            shim_instance_id,
            rpc_key,
            status,
            error_message,
            resolved_at_shim_seq,
        )
    }
    /// Strictly settles a control operation sub-item ONLY when the complete 6-tuple
    /// `(op_id, sub_index, agent_id, shim_generation_id, shim_instance_id, rpc_key)` matches
    /// verbatim in `shim_control_operations` (`R44-02`).
    #[allow(clippy::too_many_arguments)]
    pub fn settle_shim_control_op_item_verified(
        &self,
        op_id: &str,
        sub_index: i64,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        status: &str,
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<Option<ControlOpSettleOutcome>, StoreError> {
        if op_id.trim().is_empty() || sub_index < 0 {
            return Ok(None);
        }
        self.settle_shim_control_op_item_inner(
            Some((op_id, sub_index)),
            agent_id,
            shim_generation_id,
            shim_instance_id,
            rpc_key,
            status,
            error_message,
            resolved_at_shim_seq,
        )
    }
    #[allow(clippy::too_many_arguments)]
    fn settle_shim_control_op_item_inner(
        &self,
        expected_op: Option<(&str, i64)>,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        status: &str,
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<Option<ControlOpSettleOutcome>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let row: Option<StoredShimControlOperationItem> =
            if let Some((exp_op_id, exp_sub_index)) = expected_op {
                tx.query_row(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                        rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                        status, error_message, resolved_at_shim_seq
                 FROM shim_control_operations
                 WHERE op_id = ?1
                   AND sub_index = ?2
                   AND agent_id = ?3
                   AND shim_generation_id = ?4
                   AND shim_instance_id = ?5
                   AND rpc_key = ?6
                 LIMIT 1",
                    params![
                        exp_op_id,
                        exp_sub_index,
                        agent_id,
                        shim_generation_id,
                        shim_instance_id,
                        rpc_key,
                    ],
                    Self::read_control_op_row,
                )
                .optional()?
            } else {
                tx.query_row(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                        rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                        status, error_message, resolved_at_shim_seq
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND rpc_key = ?4
                 LIMIT 1",
                    params![agent_id, shim_generation_id, shim_instance_id, rpc_key],
                    Self::read_control_op_row,
                )
                .optional()?
            };
        let Some(mut item) = row else {
            return Ok(None);
        };
        let now_str = if item.target_field.is_empty() {
            Utc::now().to_rfc3339()
        } else {
            Self::next_monotonic_field_timestamp_tx(&tx, agent_id, &[item.target_field.as_str()])?
        };
        let next_seq = item.resolved_at_shim_seq.max(resolved_at_shim_seq);
        tx.execute(
            "UPDATE shim_control_operations
             SET status = ?1,
                 error_message = ?2,
                 resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?3),
                 shim_response_reclaimed = CASE
                     WHEN status IN ('applied', 'rejected') AND ?1 IN ('applied', 'rejected')
                     THEN shim_response_reclaimed
                     ELSE 0
                 END,
                 updated_at = CASE
                     WHEN status IN ('applied', 'rejected', 'write_failed', 'cancelled')
                     THEN updated_at
                     ELSE ?4
                 END
             WHERE op_id = ?5 AND sub_index = ?6",
            params![
                status,
                error_message,
                next_seq as i64,
                now_str,
                item.op_id,
                item.sub_index,
            ],
        )?;
        if next_seq > 0 {
            tx.execute(
                "UPDATE shim_rpc_bindings
                 SET resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?5)
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND rpc_key = ?4",
                params![
                    agent_id,
                    shim_generation_id,
                    shim_instance_id,
                    rpc_key,
                    next_seq as i64,
                ],
            )?;
        }
        let mut applied_to_agent = false;
        let mut next_reserved_item = None;
        if status == "applied" {
            if !item.target_field.is_empty() {
                let item_op_seq: i64 = tx
                    .query_row(
                        "SELECT op_seq FROM shim_control_operations
                         WHERE op_id = ?1 AND sub_index = ?2",
                        params![item.op_id, item.sub_index],
                        |r| r.get(0),
                    )
                    .optional()?
                    .unwrap_or(0);
                let current_field_ver: i64 = tx
                    .query_row(
                        "SELECT version FROM agent_field_versions
                         WHERE agent_id = ?1 AND field = ?2",
                        params![agent_id, item.target_field],
                        |r| r.get(0),
                    )
                    .optional()?
                    .unwrap_or(0);
                let superseded_same_instance: bool = tx.query_row(
                    "SELECT EXISTS(
                        SELECT 1 FROM shim_control_operations
                        WHERE agent_id = ?1
                          AND shim_generation_id = ?2
                          AND shim_instance_id = ?3
                          AND target_field = ?4
                          AND status = 'applied'
                          AND rpc_id_num > ?5
                     )",
                    params![
                        agent_id,
                        shim_generation_id,
                        shim_instance_id,
                        item.target_field,
                        item.rpc_id_num,
                    ],
                    |r| r.get::<_, i64>(0),
                )? != 0;
                // R40-04: Cross-instance globally monotonic field version guard — an older physical
                // instance's delayed confirmation MUST still record `status = 'applied'` on its own
                // operation row, but MUST NEVER overwrite `agents.<field>` once a strictly newer
                // cross-instance operation (or local config write) has advanced `agent_field_versions`.
                let superseded_cross_instance = if item_op_seq > 0 {
                    current_field_ver >= item_op_seq
                } else {
                    current_field_ver > 0
                };
                if !superseded_same_instance && !superseded_cross_instance {
                    applied_to_agent = true;
                    match item.target_field.as_str() {
                        "mode" => {
                            if !item.target_value.is_empty() {
                                tx.execute(
                                    "UPDATE agents SET mode_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
                                    params![item.target_value, now_str, agent_id],
                                )?;
                            }
                        }
                        "model" => {
                            let model_val = (!item.target_value.is_empty())
                                .then_some(item.target_value.as_str());
                            tx.execute(
                                "UPDATE agents SET model = ?1, updated_at = ?2 WHERE agent_id = ?3",
                                params![model_val, now_str, agent_id],
                            )?;
                        }
                        "effort" => {
                            let eff_val = (!item.target_value.is_empty())
                                .then_some(item.target_value.as_str());
                            tx.execute(
                                "UPDATE agents SET effort_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
                                params![eff_val, now_str, agent_id],
                            )?;
                        }
                        "fast_mode" => {
                            let fm = if item.target_value == "true" || item.target_value == "1" {
                                1_i64
                            } else {
                                0_i64
                            };
                            tx.execute(
                                "UPDATE agents SET fast_mode = ?1, updated_at = ?2 WHERE agent_id = ?3",
                                params![fm, now_str, agent_id],
                            )?;
                        }
                        _ => {}
                    }
                    let committed_ver = if item_op_seq > 0 {
                        item_op_seq
                    } else {
                        Self::allocate_next_field_version_tx(&tx)?
                    };
                    Self::advance_agent_field_version_tx(
                        &tx,
                        agent_id,
                        &item.target_field,
                        committed_ver,
                        &now_str,
                        &item.op_id,
                    )?;
                }
            }
            next_reserved_item = tx
                .query_row(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE op_id = ?1
                       AND sub_index > ?2
                       AND status = 'reserved'
                     ORDER BY sub_index ASC
                     LIMIT 1",
                    params![item.op_id, item.sub_index],
                    Self::read_control_op_row,
                )
                .optional()?;
        } else if matches!(status, "rejected" | "write_failed" | "cancelled") {
            let cancel_reason = if error_message.trim().is_empty() {
                format!("cancelled after step {} failed ({status})", item.sub_index)
            } else {
                format!("cancelled after prior step failed: {error_message}")
            };
            let mut unsent_keys = Vec::new();
            {
                let mut stmt = tx.prepare(
                    "SELECT rpc_key FROM shim_control_operations
                     WHERE op_id = ?1 AND sub_index > ?2 AND status = 'reserved'",
                )?;
                let rows = stmt.query_map(params![item.op_id, item.sub_index], |r| {
                    r.get::<_, String>(0)
                })?;
                for k in rows {
                    unsent_keys.push(k?);
                }
            }
            if !unsent_keys.is_empty() {
                tx.execute(
                    "UPDATE shim_control_operations
                     SET status = 'cancelled',
                         error_message = ?2,
                         resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?3),
                         updated_at = ?4
                     WHERE op_id = ?1 AND sub_index > ?5 AND status = 'reserved'",
                    params![
                        item.op_id,
                        cancel_reason,
                        next_seq as i64,
                        now_str,
                        item.sub_index,
                    ],
                )?;
                for ukey in unsent_keys {
                    tx.execute(
                        "DELETE FROM shim_rpc_bindings
                         WHERE agent_id = ?1
                           AND shim_generation_id = ?2
                           AND shim_instance_id = ?3
                           AND rpc_key = ?4",
                        params![agent_id, shim_generation_id, shim_instance_id, ukey],
                    )?;
                }
            }
        }
        tx.commit()?;
        item.status = status.to_string();
        item.error_message = error_message.to_string();
        item.resolved_at_shim_seq = next_seq;
        Ok(Some(ControlOpSettleOutcome {
            item,
            applied_to_agent,
            next_reserved_item,
        }))
    }
    /// Cold-reattach recovery scan (`R38-03` / `R39-01` / `R39-02`): inspects all operations on
    /// `(agent_id, shim_generation_id, shim_instance_id)` that still have `'reserved'` or
    /// `'dispatched'` sub-items.
    /// - If any earlier sub-item failed with a non-superseded error (`rejected`, `write_failed`,
    ///   or non-superseded `cancelled`), atomically cancels remaining `'reserved'` sub-items and
    ///   cleans their unsent `shim_rpc_bindings`. (Superseded `'cancelled'` items do NOT abort
    ///   subsequent steps on distinct fields!)
    /// - Returns `(dispatched_items, resumable_reserved_items)` ordered by `rpc_id_num ASC,
    ///   sub_index ASC`, where `dispatched_items` allows physical-shim `dispatched_control_ids`
    ///   verification for crash-before-write recovery (`R39-02`), and `resumable_reserved_items`
    ///   lists the lowest-index `'reserved'` sub-item of each op that currently has no in-flight
    ///   `'dispatched'` item.
    pub fn reconcile_and_list_pending_shim_control_ops(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Result<
        (
            Vec<StoredShimControlOperationItem>,
            Vec<StoredShimControlOperationItem>,
        ),
        StoreError,
    > {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now_str = Utc::now().to_rfc3339();
        let mut op_ids = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT op_id
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND status IN ('reserved', 'dispatched')
                 GROUP BY op_id
                 ORDER BY MIN(rpc_id_num) ASC, MIN(sub_index) ASC",
            )?;
            let rows = stmt.query_map(
                params![agent_id, shim_generation_id, shim_instance_id],
                |r| r.get::<_, String>(0),
            )?;
            for row in rows {
                op_ids.push(row?);
            }
        }
        let mut dispatched = Vec::new();
        let mut resumable = Vec::new();
        for op_id in op_ids {
            let mut items = Vec::new();
            {
                let mut stmt = tx.prepare(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE op_id = ?1
                     ORDER BY sub_index ASC",
                )?;
                let rows = stmt.query_map(params![op_id], Self::read_control_op_row)?;
                for row in rows {
                    items.push(row?);
                }
            }
            let blocking_failure = items.iter().find(|i| {
                matches!(i.status.as_str(), "rejected" | "write_failed")
                    || (i.status == "cancelled"
                        && !i.error_message.starts_with(CONTROL_OP_SUPERSEDED_PREFIX))
            });
            if let Some(failed) = blocking_failure {
                let cancel_reason = if failed.error_message.trim().is_empty() {
                    format!(
                        "cancelled after step {} failed ({})",
                        failed.sub_index, failed.status
                    )
                } else {
                    format!(
                        "cancelled after prior step failed: {}",
                        failed.error_message
                    )
                };
                for rem in items.iter().filter(|i| i.status == "reserved") {
                    tx.execute(
                        "UPDATE shim_control_operations
                         SET status = 'cancelled', error_message = ?2, updated_at = ?3
                         WHERE op_id = ?1 AND sub_index = ?4 AND status = 'reserved'",
                        params![rem.op_id, cancel_reason, now_str, rem.sub_index],
                    )?;
                    tx.execute(
                        "DELETE FROM shim_rpc_bindings
                         WHERE agent_id = ?1
                           AND shim_generation_id = ?2
                           AND shim_instance_id = ?3
                           AND rpc_key = ?4",
                        params![agent_id, shim_generation_id, shim_instance_id, rem.rpc_key],
                    )?;
                }
                for disp in items.into_iter().filter(|i| i.status == "dispatched") {
                    dispatched.push(disp);
                }
            } else {
                let mut has_dispatched = false;
                let mut first_reserved = None;
                for item in items {
                    if item.status == "dispatched" {
                        has_dispatched = true;
                        dispatched.push(item);
                    } else if item.status == "reserved" && first_reserved.is_none() {
                        first_reserved = Some(item);
                    }
                }
                if !has_dispatched && let Some(next_res) = first_reserved {
                    resumable.push(next_res);
                }
            }
        }
        tx.commit()?;
        Ok((dispatched, resumable))
    }
    /// Cold-reattach recovery scan returning resumable `'reserved'` sub-items (`R38-03`).
    pub fn reconcile_and_list_resumable_shim_control_ops(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Result<Vec<StoredShimControlOperationItem>, StoreError> {
        let (_, resumable) = self.reconcile_and_list_pending_shim_control_ops(
            agent_id,
            shim_generation_id,
            shim_instance_id,
        )?;
        Ok(resumable)
    }
    /// Terminates all still-pending (`'dispatched'` -> `'write_failed'`, `'reserved'` ->
    /// `'cancelled'`) control operations when the supervised child process genuinely exits so no
    /// operation hangs indefinitely in `'dispatched'` / `'reserved'` (`R38-03`).
    pub fn fail_pending_shim_control_ops_on_exit(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<usize, StoreError> {
        self.fail_pending_shim_control_ops_on_exit_excluding(
            agent_id,
            shim_generation_id,
            shim_instance_id,
            &[],
            error_message,
            resolved_at_shim_seq,
        )
    }
    /// Same as [`Self::fail_pending_shim_control_ops_on_exit`], while strictly preserving any
    /// `'dispatched'` row whose `rpc_key` is protected by an unsettled `R39-04` peer-confirmed
    /// settlement handoff record (`excluded_rpc_keys`).
    pub fn fail_pending_shim_control_ops_on_exit_excluding(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        excluded_rpc_keys: &[String],
        error_message: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<usize, StoreError> {
        let insp = self.inspect_control_settlement_handoff(Some(agent_id));
        if insp.had_io_error {
            // R40-05 fail-closed: never overwrite pending control ops to `write_failed` while
            // any DB-bound control-settlement handoff file is unreadable or errored.
            return Ok(0);
        }
        let mut excluded: std::collections::HashSet<String> = excluded_rpc_keys
            .iter()
            .map(|k| k.trim().to_string())
            .filter(|k| !k.is_empty())
            .collect();
        for rec in insp.records {
            if rec.shim_generation_id.trim() == shim_generation_id.trim()
                && rec.shim_instance_id.trim() == shim_instance_id.trim()
                && !rec.rpc_key.trim().is_empty()
            {
                excluded.insert(rec.rpc_key.trim().to_string());
            }
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now_str = Utc::now().to_rfc3339();
        let mut dispatched_targets: Vec<(String, i64)> = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT op_id, sub_index, rpc_key
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND status = 'dispatched'",
            )?;
            let rows = stmt.query_map(
                params![agent_id, shim_generation_id, shim_instance_id],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, i64>(1)?,
                        r.get::<_, String>(2)?,
                    ))
                },
            )?;
            for row in rows {
                let (oid, sidx, rkey) = row?;
                if !excluded.contains(rkey.trim()) {
                    dispatched_targets.push((oid, sidx));
                }
            }
        }
        let mut c1 = 0usize;
        for (oid, sidx) in dispatched_targets {
            c1 += tx.execute(
                "UPDATE shim_control_operations
                 SET status = 'write_failed',
                     error_message = ?3,
                     resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?4),
                     updated_at = ?5
                 WHERE op_id = ?1 AND sub_index = ?2 AND status = 'dispatched'",
                params![
                    oid,
                    sidx,
                    error_message,
                    resolved_at_shim_seq as i64,
                    now_str,
                ],
            )?;
        }
        let mut reserved_keys = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT rpc_key
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND status = 'reserved'",
            )?;
            let rows = stmt.query_map(
                params![agent_id, shim_generation_id, shim_instance_id],
                |r| r.get::<_, String>(0),
            )?;
            for row in rows {
                reserved_keys.push(row?);
            }
        }
        let cancel_msg = format!("cancelled because child process exited: {error_message}");
        let c2 = tx.execute(
            "UPDATE shim_control_operations
             SET status = 'cancelled',
                 error_message = ?4,
                 resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?5),
                 updated_at = ?6
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3
               AND status = 'reserved'",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                cancel_msg,
                resolved_at_shim_seq as i64,
                now_str,
            ],
        )?;
        for ukey in reserved_keys {
            tx.execute(
                "DELETE FROM shim_rpc_bindings
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND rpc_key = ?4",
                params![agent_id, shim_generation_id, shim_instance_id, ukey],
            )?;
        }
        tx.commit()?;
        Ok(c1 + c2)
    }
    /// Converges all pending control operations belonging to confirmed-dead physical shim
    /// instances of `agent_id` (`R39-03` / `R39-04`):
    /// - Optionally skips a currently live `(keep_sgen, keep_inst)` instance when replacing a
    ///   prior generation.
    /// - Strictly preserves any `'dispatched'` item whose `(shim_generation_id, shim_instance_id,
    ///   rpc_key)` is protected by an unsettled `R39-04` handoff record (`excluded_keys`).
    /// - Transitions all other `'dispatched'` -> `'write_failed'` and `'reserved'` -> `'cancelled'`
    ///   (deleting unsent `shim_rpc_bindings`).
    pub fn fail_pending_shim_control_ops_for_dead_agent(
        &self,
        agent_id: &str,
        keep_gen_inst: Option<(&str, &str)>,
        excluded_keys: &[(String, String, String)],
        error_message: &str,
    ) -> Result<usize, StoreError> {
        let excluded: std::collections::HashSet<(&str, &str, &str)> = excluded_keys
            .iter()
            .map(|(g, i, k)| (g.trim(), i.trim(), k.trim()))
            .collect();
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now_str = Utc::now().to_rfc3339();
        let mut dispatched_targets: Vec<(String, i64)> = Vec::new();
        let mut reserved_targets: Vec<(String, i64, String, String, String)> = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT op_id, sub_index, shim_generation_id, shim_instance_id, rpc_key, status
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND status IN ('dispatched', 'reserved')",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, String>(5)?,
                ))
            })?;
            for row in rows {
                let (oid, sidx, sgen, sinst, rkey, status) = row?;
                if let Some((kg, ki)) = keep_gen_inst
                    && sgen == kg
                    && sinst == ki
                {
                    continue;
                }
                if status == "dispatched" {
                    if !excluded.contains(&(sgen.trim(), sinst.trim(), rkey.trim())) {
                        dispatched_targets.push((oid, sidx));
                    }
                } else if status == "reserved" {
                    reserved_targets.push((oid, sidx, sgen, sinst, rkey));
                }
            }
        }
        let mut changed = 0usize;
        for (oid, sidx) in dispatched_targets {
            changed += tx.execute(
                "UPDATE shim_control_operations
                 SET status = 'write_failed',
                     error_message = ?3,
                     updated_at = ?4
                 WHERE op_id = ?1 AND sub_index = ?2 AND status = 'dispatched'",
                params![oid, sidx, error_message, now_str],
            )?;
        }
        let cancel_msg = format!("cancelled because child process exited: {error_message}");
        for (oid, sidx, sgen, sinst, rkey) in reserved_targets {
            changed += tx.execute(
                "UPDATE shim_control_operations
                 SET status = 'cancelled',
                     error_message = ?3,
                     updated_at = ?4
                 WHERE op_id = ?1 AND sub_index = ?2 AND status = 'reserved'",
                params![oid, sidx, cancel_msg, now_str],
            )?;
            tx.execute(
                "DELETE FROM shim_rpc_bindings
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND shim_instance_id = ?3
                   AND rpc_key = ?4",
                params![agent_id, sgen, sinst, rkey],
            )?;
        }
        tx.commit()?;
        Ok(changed)
    }
    /// Lists terminal (`applied` / `rejected`) control operation items whose shim-side `0600`
    /// control-response ledger has not yet been confirmed reclaimed (`shim_response_reclaimed = 0`)
    /// (`R41-04`).
    pub fn list_unreclaimed_settled_control_ops(
        &self,
        agent_id: Option<&str>,
        shim_instance_id: Option<&str>,
    ) -> Result<Vec<StoredShimControlOperationItem>, StoreError> {
        let conn = self.read_conn()?;
        let mut out = Vec::new();
        match (agent_id, shim_instance_id) {
            (Some(aid), Some(sinst)) => {
                let mut stmt = conn.prepare(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE agent_id = ?1
                       AND shim_instance_id = ?2
                       AND status IN ('applied', 'rejected')
                       AND shim_response_reclaimed = 0
                     ORDER BY op_seq ASC, sub_index ASC",
                )?;
                for row in stmt.query_map(params![aid, sinst], Self::read_control_op_row)? {
                    out.push(row?);
                }
            }
            (Some(aid), None) => {
                let mut stmt = conn.prepare(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE agent_id = ?1
                       AND status IN ('applied', 'rejected')
                       AND shim_response_reclaimed = 0
                     ORDER BY op_seq ASC, sub_index ASC",
                )?;
                for row in stmt.query_map(params![aid], Self::read_control_op_row)? {
                    out.push(row?);
                }
            }
            (None, Some(sinst)) => {
                let mut stmt = conn.prepare(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE shim_instance_id = ?1
                       AND status IN ('applied', 'rejected')
                       AND shim_response_reclaimed = 0
                     ORDER BY op_seq ASC, sub_index ASC",
                )?;
                for row in stmt.query_map(params![sinst], Self::read_control_op_row)? {
                    out.push(row?);
                }
            }
            (None, None) => {
                let mut stmt = conn.prepare(
                    "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                            rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                            status, error_message, resolved_at_shim_seq
                     FROM shim_control_operations
                     WHERE status IN ('applied', 'rejected')
                       AND shim_response_reclaimed = 0
                     ORDER BY op_seq ASC, sub_index ASC",
                )?;
                for row in stmt.query_map([], Self::read_control_op_row)? {
                    out.push(row?);
                }
            }
        }
        Ok(out)
    }
    /// Lists all `rpc_key`s for `shim_instance_id` that have already reached a peer-confirmed
    /// terminal status (`applied` / `rejected`) in SQLite (`R41-04`).
    pub fn list_settled_control_rpc_keys_for_instance(
        &self,
        agent_id: Option<&str>,
        shim_instance_id: &str,
    ) -> Result<std::collections::HashSet<String>, StoreError> {
        let conn = self.read_conn()?;
        let mut out = std::collections::HashSet::new();
        if let Some(aid) = agent_id {
            let mut stmt = conn.prepare(
                "SELECT rpc_key
                 FROM shim_control_operations
                 WHERE agent_id = ?1
                   AND shim_instance_id = ?2
                   AND status IN ('applied', 'rejected')",
            )?;
            for row in stmt.query_map(params![aid, shim_instance_id], |r| r.get::<_, String>(0))? {
                let k = row?;
                if !k.trim().is_empty() {
                    out.insert(k);
                }
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT rpc_key
                 FROM shim_control_operations
                 WHERE shim_instance_id = ?1
                   AND status IN ('applied', 'rejected')",
            )?;
            for row in stmt.query_map(params![shim_instance_id], |r| r.get::<_, String>(0))? {
                let k = row?;
                if !k.trim().is_empty() {
                    out.insert(k);
                }
            }
        }
        Ok(out)
    }
    /// Marks specific settled `(agent_id, shim_instance_id, rpc_key)` control operations as
    /// confirmed reclaimed on the shim side (`shim_response_reclaimed = 1`; `R41-04`).
    pub fn mark_shim_control_responses_reclaimed(
        &self,
        agent_id: &str,
        shim_instance_id: &str,
        rpc_keys: &[String],
    ) -> Result<usize, StoreError> {
        if rpc_keys.is_empty() {
            return Ok(0);
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut changed = 0usize;
        for key in rpc_keys {
            let trimmed = key.trim();
            if trimmed.is_empty() {
                continue;
            }
            changed += tx.execute(
                "UPDATE shim_control_operations
                 SET shim_response_reclaimed = 1
                 WHERE agent_id = ?1
                   AND shim_instance_id = ?2
                   AND rpc_key = ?3
                   AND status IN ('applied', 'rejected')
                   AND shim_response_reclaimed = 0",
                params![agent_id, shim_instance_id, trimmed],
            )?;
        }
        tx.commit()?;
        Ok(changed)
    }
    /// Marks all settled (`applied` / `rejected`) control operations for `(agent_id, shim_instance_id)`
    /// as reclaimed (`shim_response_reclaimed = 1`) once zero response ledger files remain on disk
    /// for that dead physical instance (`R41-04`).
    pub fn mark_all_settled_shim_control_responses_reclaimed(
        &self,
        agent_id: &str,
        shim_instance_id: &str,
    ) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let changed = conn.execute(
            "UPDATE shim_control_operations
             SET shim_response_reclaimed = 1
             WHERE agent_id = ?1
               AND shim_instance_id = ?2
               AND status IN ('applied', 'rejected')
               AND shim_response_reclaimed = 0",
            params![agent_id, shim_instance_id],
        )?;
        Ok(changed)
    }
    /// Derives the DB-isolated `0600` primary control-settlement handoff log path
    /// (`<db_path>.control-settlement.jsonl`) for `R39-04` / `R40-05` / `R41-05`. Returns `None`
    /// for pure in-memory DBs.
    pub fn control_settlement_handoff_path(&self) -> Option<std::path::PathBuf> {
        let p = self.db_path.as_deref()?;
        let mut os = p.as_os_str().to_os_string();
        os.push(".control-settlement.jsonl");
        Some(std::path::PathBuf::from(os))
    }
    fn sha256_hex_handoff_digest(digest: [u8; 32]) -> String {
        let mut hex = String::with_capacity(64);
        for b in digest {
            use std::fmt::Write as _;
            let _ = write!(hex, "{b:02x}");
        }
        hex
    }
    pub(crate) fn sha256_hex_handoff(data: &[u8]) -> String {
        use sha2::Digest as _;
        Self::sha256_hex_handoff_digest(sha2::Sha256::digest(data).into())
    }
    /// Serializes `records` plus a mandatory trailing self-seal frame into a single atomic JSONL
    /// payload (`R42-03`). Eliminates the two-file `.seal` split-brain commit window.
    fn encode_self_sealed_control_handoff_jsonl(
        records: &[DurableControlSettlementRecord],
    ) -> std::io::Result<String> {
        #[derive(Serialize)]
        #[serde(tag = "kind", rename_all = "snake_case")]
        enum FrameRef<'a> {
            Record {
                record: &'a DurableControlSettlementRecord,
            },
            Seal {
                version: u32,
                record_count: u64,
                payload_bytes: u64,
                payload_sha256: &'a str,
            },
        }
        if records.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "cannot encode empty self-sealed control-settlement handoff",
            ));
        }
        let mut payload = String::new();
        for rec in records {
            let line = serde_json::to_string(&FrameRef::Record { record: rec }).map_err(|e| {
                std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    format!("serialize control-settlement handoff record failed: {e}"),
                )
            })?;
            payload.push_str(&line);
            payload.push('\n');
        }
        let payload_bytes = payload.len() as u64;
        let payload_sha256 = Self::sha256_hex_handoff(payload.as_bytes());
        let seal_line = serde_json::to_string(&FrameRef::Seal {
            version: 1,
            record_count: records.len() as u64,
            payload_bytes,
            payload_sha256: &payload_sha256,
        })
        .map_err(|e| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("serialize control-settlement handoff self-seal failed: {e}"),
            )
        })?;
        payload.push_str(&seal_line);
        payload.push('\n');
        Ok(payload)
    }
    fn parse_control_handoff_jsonl_bytes(
        bytes: &[u8],
    ) -> std::io::Result<Vec<DurableControlSettlementRecord>> {
        use sha2::Digest as _;
        #[derive(Deserialize)]
        #[serde(tag = "kind", rename_all = "snake_case")]
        enum FrameOwned {
            Record {
                record: DurableControlSettlementRecord,
            },
            Seal {
                version: u32,
                record_count: u64,
                payload_bytes: u64,
                payload_sha256: String,
            },
        }
        if bytes.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "existing control-settlement handoff file is 0 bytes (truncated)",
            ));
        }
        if !bytes.ends_with(b"\n") {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "control-settlement handoff missing trailing newline (truncated)",
            ));
        }
        let lines: Vec<&[u8]> = bytes.split_inclusive(|&b| b == b'\n').collect();
        if lines.len() < 2 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "control-settlement handoff missing trailing seal frame or records",
            ));
        }
        let last_idx = lines.len() - 1;
        let mut out = Vec::with_capacity(last_idx);
        let mut actual_payload_bytes: u64 = 0;
        let mut payload_hasher = sha2::Sha256::new();
        for (idx, line_bytes) in lines.iter().enumerate() {
            let line_str = std::str::from_utf8(line_bytes).map_err(|e| {
                std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    format!("invalid utf8 in control-settlement handoff: {e}"),
                )
            })?;
            let Some(body) = line_str.strip_suffix('\n') else {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "control-settlement handoff line missing newline",
                ));
            };
            if body.trim().is_empty() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "unexpected empty line in control-settlement handoff",
                ));
            }
            let frame: FrameOwned = serde_json::from_str(body).map_err(|e| {
                std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    format!("corrupt control-settlement handoff frame: {e}"),
                )
            })?;
            if idx < last_idx {
                match frame {
                    FrameOwned::Record { record } => {
                        if record.version != 1
                            || record.agent_id.trim().is_empty()
                            || record.shim_generation_id.trim().is_empty()
                            || record.shim_instance_id.trim().is_empty()
                            || record.op_id.trim().is_empty()
                            || record.sub_index < 0
                            || record.rpc_key.trim().is_empty()
                            || !matches!(
                                record.status.as_str(),
                                "applied" | "rejected" | "write_failed" | "cancelled"
                            )
                        {
                            return Err(std::io::Error::new(
                                std::io::ErrorKind::InvalidData,
                                "invalid control-settlement handoff record fields",
                            ));
                        }
                        actual_payload_bytes =
                            actual_payload_bytes.saturating_add(line_bytes.len() as u64);
                        payload_hasher.update(line_bytes);
                        out.push(record);
                    }
                    FrameOwned::Seal { .. } => {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "unexpected mid-file seal frame in control-settlement handoff",
                        ));
                    }
                }
            } else {
                match frame {
                    FrameOwned::Seal {
                        version,
                        record_count,
                        payload_bytes,
                        payload_sha256,
                    } => {
                        let actual_sha = Self::sha256_hex_handoff_digest(
                            payload_hasher.clone().finalize().into(),
                        );
                        if version != 1
                            || record_count == 0
                            || record_count != out.len() as u64
                            || payload_bytes == 0
                            || payload_bytes != actual_payload_bytes
                            || payload_sha256.len() != 64
                            || payload_sha256 != actual_sha
                        {
                            return Err(std::io::Error::new(
                                std::io::ErrorKind::InvalidData,
                                "control-settlement handoff self-seal mismatch (truncated or modified)",
                            ));
                        }
                    }
                    FrameOwned::Record { .. } => {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "control-settlement handoff missing trailing seal frame",
                        ));
                    }
                }
            }
        }
        if out.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "existing control-settlement handoff has 0 valid records (truncated)",
            ));
        }
        Ok(out)
    }
    /// Legacy (pre-R42) companion `0600` integrity seal path (`<handoff_path>.seal`), retained
    /// solely for strict upgrade verification, atomic migration, and orphaned-seal fail-closed
    /// protection (`R43-02`). New writes NEVER create `.seal` files.
    pub fn legacy_control_settlement_seal_path(path: &Path) -> std::path::PathBuf {
        let mut os = path.as_os_str().to_os_string();
        os.push(".seal");
        std::path::PathBuf::from(os)
    }
    fn read_legacy_control_handoff_seal_strict(
        seal_path: &Path,
    ) -> std::io::Result<(u64, u64, String)> {
        #[derive(Deserialize)]
        struct LegacySealOwned {
            version: u32,
            record_count: u64,
            byte_len: u64,
            sha256: String,
        }
        let meta = std::fs::symlink_metadata(seal_path)?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "legacy control-settlement seal path is symlink or non-file",
            ));
        }
        let raw = std::fs::read_to_string(seal_path)?;
        let seal: LegacySealOwned = serde_json::from_str(raw.trim()).map_err(|e| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("corrupt legacy control-settlement seal: {e}"),
            )
        })?;
        if seal.version != 1
            || seal.record_count == 0
            || seal.byte_len == 0
            || seal.sha256.len() != 64
            || !seal.sha256.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "invalid legacy control-settlement seal fields",
            ));
        }
        Ok((seal.record_count, seal.byte_len, seal.sha256))
    }
    fn parse_legacy_raw_control_handoff_jsonl_bytes(
        bytes: &[u8],
    ) -> std::io::Result<Vec<DurableControlSettlementRecord>> {
        if bytes.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "existing legacy control-settlement handoff file is 0 bytes (truncated)",
            ));
        }
        if !bytes.ends_with(b"\n") {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "legacy control-settlement handoff missing trailing newline (truncated)",
            ));
        }
        let raw = std::str::from_utf8(bytes).map_err(|e| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("invalid utf8 in legacy control-settlement handoff: {e}"),
            )
        })?;
        let mut out = Vec::new();
        for line in raw.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "unexpected empty line in legacy control-settlement handoff",
                ));
            }
            let rec: DurableControlSettlementRecord =
                serde_json::from_str(trimmed).map_err(|e| {
                    std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        format!("corrupt legacy control-settlement handoff record: {e}"),
                    )
                })?;
            if rec.version != 1
                || rec.agent_id.trim().is_empty()
                || rec.shim_generation_id.trim().is_empty()
                || rec.shim_instance_id.trim().is_empty()
                || rec.op_id.trim().is_empty()
                || rec.sub_index < 0
                || rec.rpc_key.trim().is_empty()
                || !matches!(
                    rec.status.as_str(),
                    "applied" | "rejected" | "write_failed" | "cancelled"
                )
            {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "invalid legacy control-settlement handoff record fields",
                ));
            }
            out.push(rec);
        }
        if out.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "existing legacy control-settlement handoff has 0 valid records (truncated)",
            ));
        }
        Ok(out)
    }
    /// Strictly verifies EVERY handoff record's complete 6-tuple identity
    /// `(agent_id, shim_generation_id, shim_instance_id, op_id, sub_index, rpc_key)` against
    /// `shim_control_operations` BEFORE migrating any legacy pair OR settling any SQLite row
    /// (`R44-02`). Missing `(op_id, sub_index)` or any column mismatch fails closed!
    fn verify_handoff_db_bindings(
        &self,
        records: &[DurableControlSettlementRecord],
    ) -> std::io::Result<()> {
        let conn = self.conn.lock().map_err(|_| {
            std::io::Error::other("sqlite connection lock poisoned during handoff binding check")
        })?;
        for rec in records {
            if rec.sub_index < 0
                || rec.agent_id.trim().is_empty()
                || rec.shim_generation_id.trim().is_empty()
                || rec.shim_instance_id.trim().is_empty()
                || rec.op_id.trim().is_empty()
                || rec.rpc_key.trim().is_empty()
            {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "control-settlement handoff record missing required 6-tuple identity fields",
                ));
            }
            let row: Option<(String, String, String, String)> = conn
                .query_row(
                    "SELECT agent_id, shim_generation_id, shim_instance_id, rpc_key
                     FROM shim_control_operations
                     WHERE op_id = ?1 AND sub_index = ?2
                     LIMIT 1",
                    params![rec.op_id, rec.sub_index],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .optional()
                .map_err(|e| std::io::Error::other(format!("handoff binding query failed: {e}")))?;
            match row {
                Some((db_aid, db_gen, db_inst, db_rpc))
                    if db_aid == rec.agent_id
                        && db_gen == rec.shim_generation_id
                        && db_inst == rec.shim_instance_id
                        && db_rpc == rec.rpc_key => {}
                Some(_) => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "control-settlement handoff record 6-tuple binding mismatch",
                    ));
                }
                None => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "control-settlement handoff record references unknown (op_id, sub_index)",
                    ));
                }
            }
        }
        Ok(())
    }
    fn control_settlement_spill_path(db_path: &Path) -> std::path::PathBuf {
        let mut os = db_path.as_os_str().to_os_string();
        os.push(format!(
            ".control-settlement.spill-{}.jsonl",
            uuid::Uuid::new_v4().simple()
        ));
        std::path::PathBuf::from(os)
    }
    /// Discovers ALL DB-isolated handoff files (primary `<db>.control-settlement.jsonl` plus any
    /// overflow `<db>.control-settlement.spill-*.jsonl`, AND any legacy orphaned `.jsonl.seal`
    /// files whose data file is temporarily missing, ignoring `.tmp.` staging files) (`R40-05` /
    /// `R41-05` / `R42-03` / `R43-02`).
    fn list_control_handoff_files_unlocked(
        db_path: &Path,
    ) -> std::io::Result<Vec<std::path::PathBuf>> {
        let Some(parent) = db_path.parent() else {
            return Ok(Vec::new());
        };
        let Some(db_name) = db_path.file_name().and_then(|n| n.to_str()) else {
            return Ok(Vec::new());
        };
        let primary_name = format!("{db_name}.control-settlement.jsonl");
        let spill_prefix = format!("{db_name}.control-settlement.spill-");
        let entries = match std::fs::read_dir(parent) {
            Ok(it) => it,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(e),
        };
        let mut primary = None;
        let mut spills = std::collections::BTreeSet::new();
        for entry_res in entries {
            let entry = entry_res?;
            let name = entry.file_name();
            let Some(name_str) = name.to_str() else {
                continue;
            };
            if name_str.contains(".tmp.") {
                continue;
            }
            let logical_name = name_str.strip_suffix(".seal").unwrap_or(name_str);
            if logical_name == primary_name {
                primary = Some(parent.join(logical_name));
            } else if logical_name.starts_with(&spill_prefix) && logical_name.ends_with(".jsonl") {
                spills.insert(parent.join(logical_name));
            }
        }
        let mut out = Vec::new();
        if let Some(p) = primary {
            out.push(p);
        }
        out.extend(spills);
        Ok(out)
    }
    /// Strictly reads and verifies a single `0600` handoff file (`R40-05` / `R41-05` / `R42-03` /
    /// `R43-02`). Handles BOTH current single-file self-sealed JSONL and legacy Round 42 `(raw
    /// JSONL + 0600 .seal)` upgrade pairs:
    /// - Data absent & `.seal` absent -> `Ok(Vec::new())`
    /// - Data absent & `.seal` present (orphaned legacy `.seal`) -> `Err` (fail-closed!)
    /// - Data present & `.seal` absent -> strict single-file self-sealed verification
    /// - Data present & `.seal` present -> if data is already valid self-sealed JSONL (interrupted
    ///   migration tail), removes stale `.seal` and returns records; otherwise strictly verifies
    ///   legacy `.seal`, raw JSONL records, and SQLite operation/instance bindings, then atomically
    ///   migrates via `tmp + sync_all + rename(tmp -> data)` and unlinks `.seal`!
    fn read_control_handoff_file_strict_with_store(
        &self,
        path: &Path,
    ) -> std::io::Result<Vec<DurableControlSettlementRecord>> {
        let seal_path = Self::legacy_control_settlement_seal_path(path);
        let seal_exists = match std::fs::symlink_metadata(&seal_path) {
            Ok(_) => true,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
            Err(e) => return Err(e),
        };
        let meta = match std::fs::symlink_metadata(path) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                if seal_exists {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "legacy sealed control-settlement handoff file is missing (orphaned .seal)",
                    ));
                }
                return Ok(Vec::new());
            }
            Err(e) => return Err(e),
        };
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "control-settlement handoff path is symlink or non-file",
            ));
        }
        let bytes = std::fs::read(path)?;
        if !seal_exists {
            let records = Self::parse_control_handoff_jsonl_bytes(&bytes)?;
            self.verify_handoff_db_bindings(&records)?;
            return Ok(records);
        }
        // Both `path` and legacy `.seal` exist:
        // (1) Interrupted migration where `rename(tmp -> path)` already committed valid
        //     self-sealed JSONL before `remove_file(seal)` ran -> verify 6-tuple DB bindings AND
        //     propagate any non-`NotFound` `.seal` deletion failure (`R44-02` / `R44-04`) so the
        //     self-sealed data file is NEVER deleted ahead of an unremovable `.seal`!
        if let Ok(records) = Self::parse_control_handoff_jsonl_bytes(&bytes) {
            self.verify_handoff_db_bindings(&records)?;
            match std::fs::remove_file(&seal_path) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
            #[cfg(unix)]
            if let Some(parent) = seal_path.parent()
                && let Ok(dir) = std::fs::File::open(parent)
            {
                let _ = dir.sync_all();
            }
            return Ok(records);
        }
        // (2) Authentic legacy Round 42 `(raw JSONL + 0600 .seal)` pair: verify `.seal`, raw
        //     records, SHA-256/count/len (or legal forward-append prefix WITH exact prefix record
        //     count `R44-03`), and complete 6-tuple DB bindings (`R44-02`) BEFORE atomically
        //     migrating to single-file self-sealed JSONL!
        let (seal_count, seal_len, seal_sha) =
            Self::read_legacy_control_handoff_seal_strict(&seal_path)?;
        let records = Self::parse_legacy_raw_control_handoff_jsonl_bytes(&bytes)?;
        let actual_len = bytes.len() as u64;
        let actual_count = records.len() as u64;
        let actual_sha = Self::sha256_hex_handoff(&bytes);
        let exact_match = actual_len == seal_len
            && actual_count == seal_count
            && actual_sha.eq_ignore_ascii_case(&seal_sha);
        let forward_append_match = !exact_match
            && actual_len > seal_len
            && actual_count > seal_count
            && usize::try_from(seal_len).ok().is_some_and(|prefix_len| {
                bytes.get(..prefix_len).is_some_and(|prefix| {
                    prefix.ends_with(b"\n")
                        && Self::sha256_hex_handoff(prefix).eq_ignore_ascii_case(&seal_sha)
                        && Self::parse_legacy_raw_control_handoff_jsonl_bytes(prefix)
                            .is_ok_and(|prefix_recs| prefix_recs.len() as u64 == seal_count)
                })
            });
        if !exact_match && !forward_append_match {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "legacy control-settlement handoff seal mismatch (truncated or modified)",
            ));
        }
        self.verify_handoff_db_bindings(&records)?;
        Self::write_control_handoff_records_unlocked(path, &records)?;
        match std::fs::remove_file(&seal_path) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        #[cfg(unix)]
        if let Some(parent) = seal_path.parent()
            && let Ok(dir) = std::fs::File::open(parent)
        {
            let _ = dir.sync_all();
        }
        Ok(records)
    }
    fn merge_handoff_record(
        records: &mut Vec<DurableControlSettlementRecord>,
        rec: DurableControlSettlementRecord,
    ) {
        if let Some(existing) = records.iter_mut().find(|r| {
            r.agent_id == rec.agent_id
                && r.shim_generation_id == rec.shim_generation_id
                && r.shim_instance_id == rec.shim_instance_id
                && r.op_id == rec.op_id
                && r.sub_index == rec.sub_index
                && r.rpc_key == rec.rpc_key
        }) {
            existing.frame_seq = existing.frame_seq.max(rec.frame_seq);
            if !rec.target_field.is_empty() {
                existing.target_field = rec.target_field;
                existing.target_value = rec.target_value;
            }
            existing.status = rec.status;
            existing.error_message = rec.error_message;
        } else {
            records.push(rec);
        }
    }
    /// Atomically writes a single-file `0600` self-sealed control-settlement handoff file via ONE
    /// POSIX `rename` (`tmp + sync_all + rename + dir sync_all`), or removes `legacy_seal` FIRST
    /// and ONLY THEN removes `path` when `records` is empty (`R42-03` / `R44-04`). Leaves the
    /// prior file 100% intact if `.seal` removal or atomic replace fails.
    pub(crate) fn write_control_handoff_records_unlocked(
        path: &Path,
        records: &[DurableControlSettlementRecord],
    ) -> std::io::Result<()> {
        if let Ok(meta) = std::fs::symlink_metadata(path)
            && (meta.file_type().is_symlink() || !meta.is_file())
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "refusing symlink or non-file control-settlement handoff path",
            ));
        }
        if records.is_empty() {
            // R44-04: ALWAYS unlink & durably sync any legacy `.seal` BEFORE deleting `path` so
            // a transient `.seal` removal error can NEVER create a self-inflicted orphaned `.seal`.
            let legacy_seal = Self::legacy_control_settlement_seal_path(path);
            match std::fs::remove_file(&legacy_seal) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
            #[cfg(unix)]
            if let Some(parent) = legacy_seal.parent()
                && let Ok(dir) = std::fs::File::open(parent)
            {
                let _ = dir.sync_all();
            }
            match std::fs::remove_file(path) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
            #[cfg(unix)]
            if let Some(parent) = path.parent()
                && let Ok(dir) = std::fs::File::open(parent)
            {
                let _ = dir.sync_all();
            }
            return Ok(());
        }
        let encoded = Self::encode_self_sealed_control_handoff_jsonl(records)?;
        let mut tmp_os = path.as_os_str().to_os_string();
        tmp_os.push(format!(
            ".tmp.{}.{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let tmp_path = std::path::PathBuf::from(tmp_os);
        let mut opts = std::fs::OpenOptions::new();
        opts.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts.open(&tmp_path)?;
        use std::io::Write as _;
        if let Err(err) = file
            .write_all(encoded.as_bytes())
            .and_then(|()| file.sync_all())
        {
            drop(file);
            let _ = std::fs::remove_file(&tmp_path);
            return Err(err);
        }
        drop(file);
        if let Err(err) = std::fs::rename(&tmp_path, path) {
            let _ = std::fs::remove_file(&tmp_path);
            return Err(err);
        }
        #[cfg(unix)]
        if let Some(parent) = path.parent()
            && let Ok(dir) = std::fs::File::open(parent)
        {
            let _ = dir.sync_all();
        }
        Ok(())
    }
    /// Persists a peer-confirmed control settlement handoff record into a single-file `0600`
    /// POSIX-atomic self-sealed JSONL file (`R39-04` / `R40-05` / `R41-05` / `R42-03`):
    /// - When `<db_path>.control-settlement.jsonl` is absent or strictly valid self-sealed JSONL,
    ///   merges `rec` and commits via one atomic `tmp + sync_all + rename`.
    /// - When the primary file is unreadable (`chmod 000`), 0-byte truncated, corrupt, symlinked,
    ///   or cannot be atomically replaced, NEVER touches/truncates/unlinks it — instead updates an
    ///   existing healthy `.spill-*.jsonl` atomically or creates a fresh isolated `0600`
    ///   self-sealed `<db_path>.control-settlement.spill-<uuid>.jsonl`!
    pub fn persist_control_settlement_handoff(
        &self,
        rec: &DurableControlSettlementRecord,
    ) -> Result<(), StoreError> {
        let Some(db_path) = self.db_path.as_deref() else {
            return Ok(());
        };
        let Some(primary_path) = self.control_settlement_handoff_path() else {
            return Ok(());
        };
        let _guard = self
            .control_handoff_io_lock
            .lock()
            .map_err(|_| StoreError::LockPoisoned)?;
        if let Ok(mut existing) = self.read_control_handoff_file_strict_with_store(&primary_path) {
            Self::merge_handoff_record(&mut existing, rec.clone());
            if Self::write_control_handoff_records_unlocked(&primary_path, &existing).is_ok() {
                return Ok(());
            }
        }
        // Primary handoff path is unreadable/truncated/corrupt/unwritable: NEVER overwrite or
        // unlink it. Deduplicate against or atomically update an existing healthy `.spill-*.jsonl`
        // file if present; otherwise atomically create a fresh isolated `0600` self-sealed spill.
        if let Ok(files) = Self::list_control_handoff_files_unlocked(db_path) {
            let mut last_writable_spill: Option<(
                std::path::PathBuf,
                Vec<DurableControlSettlementRecord>,
            )> = None;
            for path in files {
                if path == primary_path {
                    continue;
                }
                if let Ok(existing) = self.read_control_handoff_file_strict_with_store(&path) {
                    if existing.iter().any(|e| {
                        e.agent_id == rec.agent_id
                            && e.shim_generation_id == rec.shim_generation_id
                            && e.shim_instance_id == rec.shim_instance_id
                            && e.op_id == rec.op_id
                            && e.sub_index == rec.sub_index
                            && e.rpc_key == rec.rpc_key
                            && e.status == rec.status
                    }) {
                        return Ok(());
                    }
                    last_writable_spill = Some((path, existing));
                }
            }
            if let Some((spill, mut existing)) = last_writable_spill {
                Self::merge_handoff_record(&mut existing, rec.clone());
                if Self::write_control_handoff_records_unlocked(&spill, &existing).is_ok() {
                    return Ok(());
                }
            }
        }
        let spill_path = Self::control_settlement_spill_path(db_path);
        Self::write_control_handoff_records_unlocked(&spill_path, std::slice::from_ref(rec))?;
        Ok(())
    }
    /// Inspects ALL uncollected `R39-04` / `R40-05` handoff files (primary + overflow spills)
    /// fail-closed: distinguishes `NotFound` from permission/I/O/corruption errors (`had_io_error`).
    pub fn inspect_control_settlement_handoff(
        &self,
        agent_id: Option<&str>,
    ) -> ControlHandoffInspection {
        let Some(db_path) = self.db_path.as_deref() else {
            return ControlHandoffInspection::default();
        };
        let Ok(_guard) = self.control_handoff_io_lock.lock() else {
            return ControlHandoffInspection {
                records: Vec::new(),
                had_io_error: true,
            };
        };
        let files = match Self::list_control_handoff_files_unlocked(db_path) {
            Ok(f) => f,
            Err(_) => {
                return ControlHandoffInspection {
                    records: Vec::new(),
                    had_io_error: true,
                };
            }
        };
        let mut out = ControlHandoffInspection::default();
        for file in files {
            match self.read_control_handoff_file_strict_with_store(&file) {
                Ok(recs) => {
                    for rec in recs {
                        if agent_id.is_none_or(|aid| rec.agent_id == aid) {
                            Self::merge_handoff_record(&mut out.records, rec);
                        }
                    }
                }
                Err(_) => {
                    out.had_io_error = true;
                }
            }
        }
        out
    }
    /// Lists all currently readable uncollected `R39-04` durable control settlement handoff
    /// records (optionally filtered by `agent_id`). Prefer [`Self::inspect_control_settlement_handoff`]
    /// whenever callers need fail-closed `had_io_error` detection (`R40-05`).
    pub fn list_control_settlement_handoff(
        &self,
        agent_id: Option<&str>,
    ) -> Vec<DurableControlSettlementRecord> {
        self.inspect_control_settlement_handoff(agent_id).records
    }
    /// Per-file fail-closed idempotent replay of ALL `R39-04` / `R40-05` handoff files (primary +
    /// overflow spills). Never touches or deletes an unreadable/malformed file (sets
    /// `report.had_io_error = true` and continues replaying other readable files); reclaims a file
    /// strictly after all of its records have committed cleanly to SQLite.
    pub fn replay_control_settlement_handoff_report(
        &self,
        agent_id: Option<&str>,
    ) -> Result<ControlHandoffReplayReport, StoreError> {
        let Some(db_path) = self.db_path.as_deref() else {
            return Ok(ControlHandoffReplayReport::default());
        };
        let _guard = self
            .control_handoff_io_lock
            .lock()
            .map_err(|_| StoreError::LockPoisoned)?;
        let files = match Self::list_control_handoff_files_unlocked(db_path) {
            Ok(f) => f,
            Err(_) => {
                return Ok(ControlHandoffReplayReport {
                    had_io_error: true,
                    ..ControlHandoffReplayReport::default()
                });
            }
        };
        let mut report = ControlHandoffReplayReport::default();
        for file in files {
            let raw_records = match self.read_control_handoff_file_strict_with_store(&file) {
                Ok(r) => r,
                Err(_) => {
                    report.had_io_error = true;
                    continue;
                }
            };
            if raw_records.is_empty() {
                continue;
            }
            let mut deduped = Vec::with_capacity(raw_records.len());
            for rec in raw_records {
                Self::merge_handoff_record(&mut deduped, rec);
            }
            let mut remaining = Vec::with_capacity(deduped.len());
            let mut changed_file = false;
            for rec in deduped {
                if let Some(aid) = agent_id
                    && rec.agent_id != aid
                {
                    remaining.push(rec);
                    continue;
                }
                match self.settle_shim_control_op_item_verified(
                    &rec.op_id,
                    rec.sub_index,
                    &rec.agent_id,
                    &rec.shim_generation_id,
                    &rec.shim_instance_id,
                    &rec.rpc_key,
                    &rec.status,
                    &rec.error_message,
                    rec.frame_seq,
                ) {
                    Ok(Some(outcome)) => {
                        report.settled_count += 1;
                        changed_file = true;
                        if outcome.applied_to_agent
                            && !report.updated_agents.contains(&rec.agent_id)
                        {
                            report.updated_agents.push(rec.agent_id.clone());
                        }
                    }
                    Ok(None) => {
                        report.had_io_error = true;
                        remaining.push(rec);
                    }
                    Err(_) => {
                        remaining.push(rec);
                    }
                }
            }
            if changed_file
                && Self::write_control_handoff_records_unlocked(&file, &remaining).is_err()
            {
                report.had_io_error = true;
            }
        }
        Ok(report)
    }
    /// Idempotently replays all readable `R39-04` / `R40-05` control settlement handoff files and
    /// returns `(settled_count, updated_agent_ids)`.
    pub fn replay_control_settlement_handoff(
        &self,
        agent_id: Option<&str>,
    ) -> Result<(usize, Vec<String>), StoreError> {
        let report = self.replay_control_settlement_handoff_report(agent_id)?;
        Ok((report.settled_count, report.updated_agents))
    }
    /// Returns `true` if at least one control operation for `(agent_id, shim_generation_id,
    /// target_field)` has already settled as `'applied'`, so an asynchronously-queued boot or
    /// replayed `SessionInitialized` event can never regress an explicitly applied field.
    pub fn has_applied_shim_control_op_for_field(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        target_field: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let count: i64 = conn.query_row(
            "SELECT COUNT(*)
             FROM shim_control_operations
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND target_field = ?3
               AND status = 'applied'",
            params![agent_id, shim_generation_id, target_field],
            |r| r.get(0),
        )?;
        Ok(count > 0)
    }
    /// Queries all persisted sub-items for a control operation `op_id` (`R37-02` / `R38-03`),
    /// ordered by `sub_index ASC`. Works across caller timeouts, retries, and daemon cold
    /// reattaches.
    pub fn get_shim_control_operation_by_op_id(
        &self,
        op_id: &str,
    ) -> Result<Vec<StoredShimControlOperationItem>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                    rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                    status, error_message, resolved_at_shim_seq
             FROM shim_control_operations
             WHERE op_id = ?1
             ORDER BY sub_index ASC",
        )?;
        let rows = stmt.query_map(params![op_id], Self::read_control_op_row)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
    /// Lists all still-pending (`status IN ('reserved', 'dispatched')`) control operation items
    /// scoped to `(agent_id, shim_generation_id, shim_instance_id)` for cold-reattach hydration
    /// (`R37-02` / `R38-03`).
    pub fn list_pending_shim_control_operations(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Vec<StoredShimControlOperationItem> {
        let Ok(conn) = self.read_conn() else {
            return Vec::new();
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                    rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                    status, error_message, resolved_at_shim_seq
             FROM shim_control_operations
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3
               AND status IN ('reserved', 'dispatched')
             ORDER BY rpc_id_num ASC, sub_index ASC",
        ) else {
            return Vec::new();
        };
        let Ok(rows) = stmt.query_map(
            params![agent_id, shim_generation_id, shim_instance_id],
            Self::read_control_op_row,
        ) else {
            return Vec::new();
        };
        rows.flatten().collect()
    }
    /// Lists all still-pending (`status IN ('reserved', 'dispatched')`) control operation items
    /// across ALL shim generations/instances of `agent_id` for dead-instance startup convergence
    /// (`R39-03` / `R39-04`).
    pub fn list_all_pending_shim_control_operations_for_agent(
        &self,
        agent_id: &str,
    ) -> Vec<StoredShimControlOperationItem> {
        let Ok(conn) = self.read_conn() else {
            return Vec::new();
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                    rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                    status, error_message, resolved_at_shim_seq
             FROM shim_control_operations
             WHERE agent_id = ?1
               AND status IN ('reserved', 'dispatched')
             ORDER BY rpc_id_num ASC, sub_index ASC",
        ) else {
            return Vec::new();
        };
        let Ok(rows) = stmt.query_map(params![agent_id], Self::read_control_op_row) else {
            return Vec::new();
        };
        rows.flatten().collect()
    }
    /// Persists an outbound JSON-RPC binding (`kind = "prompt"` or `"control"`) scoped strictly
    /// by `(agent_id, shim_generation_id, shim_instance_id, rpc_key)` BEFORE writing the request
    /// to shim stdin (`R34-01` / `R35-01`). Also advances `shim_rpc_id_watermarks` atomically.
    pub fn upsert_shim_rpc_binding(&self, rec: &StoredShimRpcBinding) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO shim_rpc_bindings (
                agent_id, shim_generation_id, shim_instance_id, rpc_key, rpc_id_num,
                kind, turn_id, method, resolved_at_shim_seq, created_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
             ON CONFLICT(agent_id, shim_generation_id, shim_instance_id, rpc_key) DO UPDATE SET
                rpc_id_num = excluded.rpc_id_num,
                kind = excluded.kind,
                turn_id = CASE WHEN excluded.turn_id != '' THEN excluded.turn_id ELSE shim_rpc_bindings.turn_id END,
                method = CASE WHEN excluded.method != '' THEN excluded.method ELSE shim_rpc_bindings.method END,
                resolved_at_shim_seq = MAX(shim_rpc_bindings.resolved_at_shim_seq, excluded.resolved_at_shim_seq)",
            params![
                rec.agent_id,
                rec.shim_generation_id,
                rec.shim_instance_id,
                rec.rpc_key,
                rec.rpc_id_num,
                rec.kind,
                rec.turn_id,
                rec.method,
                rec.resolved_at_shim_seq as i64,
                now_str,
            ],
        )?;
        if rec.rpc_id_num > 0 {
            let next_wm = rec.rpc_id_num.saturating_add(1);
            tx.execute(
                "INSERT INTO shim_rpc_id_watermarks (
                    agent_id, shim_generation_id, shim_instance_id, next_rpc_id, updated_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(agent_id, shim_generation_id, shim_instance_id) DO UPDATE SET
                    next_rpc_id = MAX(shim_rpc_id_watermarks.next_rpc_id, excluded.next_rpc_id),
                    updated_at = excluded.updated_at",
                params![
                    rec.agent_id,
                    rec.shim_generation_id,
                    rec.shim_instance_id,
                    next_wm,
                    now_str,
                ],
            )?;
        }
        tx.commit()?;
        Ok(())
    }
    /// Removes a JSON-RPC binding strictly after a confirmed pre-send write failure (never on
    /// `WriteAckTimedOut` / uncertain delivery, `R34-01`).
    pub fn delete_shim_rpc_binding(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM shim_rpc_bindings
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3
               AND rpc_key = ?4",
            params![agent_id, shim_generation_id, shim_instance_id, rpc_key],
        )?;
        Ok(())
    }
    /// Marks a persisted JSON-RPC binding as observed-resolved at `resolved_at_shim_seq` without
    /// deleting it yet; actual deletion waits until `confirmed_shim_cursor >= resolved_at_shim_seq`
    /// with zero unrecovered gaps (`R34-01`).
    pub fn mark_shim_rpc_binding_resolved(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
        rpc_key: &str,
        resolved_at_shim_seq: u64,
    ) -> Result<(), StoreError> {
        if resolved_at_shim_seq == 0 {
            return Ok(());
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE shim_rpc_bindings
             SET resolved_at_shim_seq = MAX(resolved_at_shim_seq, ?5)
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3
               AND rpc_key = ?4",
            params![
                agent_id,
                shim_generation_id,
                shim_instance_id,
                rpc_key,
                resolved_at_shim_seq as i64,
            ],
        )?;
        Ok(())
    }
    /// Lists all persisted JSON-RPC bindings scoped strictly to `(agent_id, shim_generation_id,
    /// shim_instance_id)` for cold-reattach hydration and legacy-gap suffix attribution (`R34-01`).
    pub fn list_shim_rpc_bindings(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        shim_instance_id: &str,
    ) -> Vec<StoredShimRpcBinding> {
        let Ok(conn) = self.read_conn() else {
            return Vec::new();
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT rpc_key, rpc_id_num, kind, turn_id, method, resolved_at_shim_seq
             FROM shim_rpc_bindings
             WHERE agent_id = ?1
               AND shim_generation_id = ?2
               AND shim_instance_id = ?3
             ORDER BY rowid ASC",
        ) else {
            return Vec::new();
        };
        stmt.query_map(
            params![agent_id, shim_generation_id, shim_instance_id],
            |r| {
                Ok(StoredShimRpcBinding {
                    agent_id: agent_id.to_string(),
                    shim_generation_id: shim_generation_id.to_string(),
                    shim_instance_id: shim_instance_id.to_string(),
                    rpc_key: r.get(0)?,
                    rpc_id_num: r.get(1)?,
                    kind: r.get(2)?,
                    turn_id: r.get(3)?,
                    method: r.get(4)?,
                    resolved_at_shim_seq: r.get::<_, i64>(5)?.max(0) as u64,
                })
            },
        )
        .ok()
        .map(|rows| rows.flatten().collect())
        .unwrap_or_default()
    }
}
