//! Durable pending/resolved permission gates and atomic plan-approval commits.

use std::collections::HashMap;

use chrono::Utc;
use orbit_protocol::{AgentStatus, AgentSummary, SessionMode, TimelineEvent, TimelinePayload};
use rusqlite::{OptionalExtension, params};

use crate::{
    AGENT_SELECT_COLS, OrbitStore, StoreError, load_foreground_started_at_ms_conn,
    load_queued_prompts_for_agent, map_agent_row, sync_turn_lifecycle_for_status_in_tx,
};

/// Atomic outcome of [`OrbitStore::commit_plan_approval_atomic`], executed inside a single
/// `IMMEDIATE` transaction keyed by `(agent_id, request_id)`.
#[derive(Debug, Clone)]
#[allow(clippy::large_enum_variant)]
pub enum PlanApprovalCommitOutcome {
    Committed {
        pre_updated: Option<AgentSummary>,
        resolved_event: TimelineEvent,
        post_updated: Option<AgentSummary>,
    },
    AlreadyCommitted,
    Conflict(String),
}

/// Durable persisted pending permission gate and provider-side RPC routing metadata surviving
/// daemon cold restarts & `AliveButBusy` transient outages (R20-03).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredPendingPermissionRequest {
    pub agent_id: String,
    pub request_id: String,
    pub shim_generation_id: String,
    pub source_shim_seq: u64,
    pub turn_id: Option<String>,
    pub provider_rpc_id_json: String,
    pub provider_routing_json: String,
    pub summary_json: String,
    pub created_at: String,
}

/// Durably persisted terminal identity for a resolved permission request within a live shim
/// generation so lagged-cursor replays NEVER mint a second UUID or reopen a pending gate (R21-03).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredResolvedPermissionRequest {
    pub agent_id: String,
    pub request_id: String,
    pub shim_generation_id: String,
    pub source_shim_seq: u64,
    pub turn_id: Option<String>,
    pub provider_rpc_id_json: String,
    pub decision: String,
    pub resolved_at: String,
}

impl OrbitStore {
    /// Durably persists (or updates) an active pending permission gate + its provider RPC routing
    /// metadata so cold daemon restarts and `AliveButBusy` transient windows preserve both the
    /// daemon's pending list and the provider's RPC reply route (R20-03 / R21-03).
    ///
    /// Never resurrects a `request_id` already committed to `resolved_permission_requests`.
    pub fn upsert_pending_permission_request(
        &self,
        rec: &StoredPendingPermissionRequest,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let already_resolved: bool = conn
            .query_row(
                "SELECT EXISTS(
                    SELECT 1 FROM resolved_permission_requests
                    WHERE agent_id = ?1 AND request_id = ?2
                 )",
                params![rec.agent_id, rec.request_id],
                |r| r.get(0),
            )
            .unwrap_or(false);
        if already_resolved {
            return Ok(());
        }
        conn.execute(
            "INSERT INTO pending_permission_requests
                (agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                 provider_rpc_id_json, provider_routing_json, summary_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
             ON CONFLICT(agent_id, request_id) DO UPDATE SET
                shim_generation_id = CASE
                    WHEN excluded.shim_generation_id != '' THEN excluded.shim_generation_id
                    ELSE pending_permission_requests.shim_generation_id
                END,
                source_shim_seq = CASE
                    WHEN excluded.source_shim_seq > 0 THEN excluded.source_shim_seq
                    ELSE pending_permission_requests.source_shim_seq
                END,
                turn_id = COALESCE(excluded.turn_id, pending_permission_requests.turn_id),
                provider_rpc_id_json = CASE
                    WHEN excluded.provider_rpc_id_json != 'null' THEN excluded.provider_rpc_id_json
                    ELSE pending_permission_requests.provider_rpc_id_json
                END,
                provider_routing_json = CASE
                    WHEN excluded.provider_routing_json != '{}' THEN excluded.provider_routing_json
                    ELSE pending_permission_requests.provider_routing_json
                END,
                summary_json = excluded.summary_json",
            params![
                rec.agent_id,
                rec.request_id,
                rec.shim_generation_id,
                rec.source_shim_seq as i64,
                rec.turn_id,
                rec.provider_rpc_id_json,
                rec.provider_routing_json,
                rec.summary_json,
                rec.created_at,
            ],
        )?;
        Ok(())
    }
    fn collect_resolved_permission_ids_for_agent(
        conn: &rusqlite::Connection,
        agent_id: &str,
    ) -> std::collections::HashSet<String> {
        let mut resolved = std::collections::HashSet::new();
        if let Ok(mut stmt) =
            conn.prepare("SELECT request_id FROM resolved_permission_requests WHERE agent_id = ?1")
            && let Ok(rows) = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
        {
            for id in rows.flatten() {
                if !id.is_empty() {
                    resolved.insert(id);
                }
            }
        }
        if let Ok(mut stmt) = conn.prepare(
            "SELECT payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'permission_resolved'",
        ) && let Ok(rows) = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
        {
            for raw in rows.flatten() {
                if let Ok(TimelinePayload::PermissionResolved { request_id, .. }) =
                    serde_json::from_str::<TimelinePayload>(&raw)
                    && !request_id.is_empty()
                {
                    resolved.insert(request_id);
                }
            }
        }
        resolved
    }
    /// Returns `true` when `(agent_id, request_id)` already has a durable terminal resolution in
    /// `resolved_permission_requests` OR `timeline_events` (`permission_resolved`) (R21-03 / R21-04).
    pub fn is_permission_request_resolved(
        &self,
        agent_id: &str,
        request_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        Ok(Self::collect_resolved_permission_ids_for_agent(&conn, agent_id).contains(request_id))
    }
    /// Atomically commit a provider-delivered plan approval in a single SQLite transaction keyed
    /// by `(agent_id, request_id)`:
    /// - If `(agent_id, request_id)` was ALREADY resolved with a different decision (e.g.
    ///   `"cancelled"` on daemon restart vs `"approved"`), returns `Conflict(stored_decision)`
    ///   without mutating `agents.mode_json` or appending events.
    /// - If `(agent_id, request_id)` was ALREADY resolved with the SAME decision, cleans up any
    ///   stale `pending_permission_requests` row and returns `AlreadyCommitted` WITHOUT
    ///   overwriting `agents.mode_json` (preserving any later mode downgrade).
    /// - Otherwise, atomically updates `agents.mode_json` (when `target_mode_if_approve` is
    ///   `Some`), records `resolved_permission_requests` + `PermissionResolved` timeline event,
    ///   deletes `pending_permission_requests`, and clears attention/status.
    #[allow(clippy::too_many_arguments)]
    pub fn commit_plan_approval_atomic(
        &self,
        agent_id: &str,
        request_id: &str,
        decision: &str,
        target_mode_if_approve: Option<&SessionMode>,
        clear_attention: bool,
        set_idle: bool,
    ) -> Result<PlanApprovalCommitOutcome, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        // 1. Check any durable terminal decision inside the SAME transaction.
        let mut existing_decision: Option<String> = tx
            .query_row(
                "SELECT decision FROM resolved_permission_requests
                 WHERE agent_id = ?1 AND request_id = ?2
                 LIMIT 1",
                params![agent_id, request_id],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        if existing_decision.is_none() {
            let mut stmt = tx.prepare(
                "SELECT payload_json FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'permission_resolved'
                 ORDER BY seq DESC",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;
            for raw in rows.flatten() {
                if let Ok(TimelinePayload::PermissionResolved {
                    request_id: rid,
                    decision: stored_dec,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&raw)
                    && rid == request_id
                {
                    let trimmed = stored_dec.trim();
                    if !trimmed.is_empty() {
                        existing_decision = Some(trimmed.to_string());
                        break;
                    }
                }
            }
        }
        if let Some(stored) = existing_decision {
            if !stored.eq_ignore_ascii_case(decision) {
                return Ok(PlanApprovalCommitOutcome::Conflict(stored));
            }
            tx.execute(
                "DELETE FROM pending_permission_requests WHERE agent_id = ?1 AND request_id = ?2",
                params![agent_id, request_id],
            )?;
            tx.commit()?;
            return Ok(PlanApprovalCommitOutcome::AlreadyCommitted);
        }

        // 2. First-time commit: update mode (if approving), record durable resolution + timeline
        //    event, remove pending row, and clear attention/status atomically.
        let mut pre_updated = None;
        if let Some(md) = target_mode_if_approve {
            let mode_json = serde_json::to_string(md)?;
            let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, &["mode"])?;
            tx.execute(
                "UPDATE agents SET mode_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
                params![mode_json, now, agent_id],
            )?;
            let ver = Self::allocate_next_field_version_tx(&tx)?;
            Self::advance_agent_field_version_tx(&tx, agent_id, "mode", ver, &now, "")?;
            let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
            let mut ag = tx
                .query_row(&sql, params![agent_id], map_agent_row)
                .optional()?;
            if let Some(ref mut a) = ag {
                a.queued_prompts = load_queued_prompts_for_agent(&tx, &a.agent_id)?;
                a.foreground_started_at_ms =
                    load_foreground_started_at_ms_conn(&tx, &a.agent_id, &a.status);
            }
            pre_updated = ag;
        }

        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO resolved_permission_requests
                (agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                 provider_rpc_id_json, decision, resolved_at)
             VALUES (?1, ?2, '', 0, NULL, 'null', ?3, ?4)
             ON CONFLICT(agent_id, request_id) DO NOTHING",
            params![agent_id, request_id, decision, now_str],
        )?;
        let (resolved_event, _) = self.append_timeline_event_in_tx(
            &tx,
            agent_id,
            1,
            None,
            TimelinePayload::PermissionResolved {
                request_id: request_id.to_string(),
                decision: decision.to_string(),
            },
        )?;
        tx.execute(
            "DELETE FROM pending_permission_requests WHERE agent_id = ?1 AND request_id = ?2",
            params![agent_id, request_id],
        )?;

        let mut post_updated = None;
        if clear_attention {
            let state_str = serde_json::to_string(&orbit_protocol::AttentionState::None)?
                .trim_matches('"')
                .to_string();
            tx.execute(
                "UPDATE agents SET attention_state = ?1 WHERE agent_id = ?2",
                params![state_str, agent_id],
            )?;
            if set_idle {
                let now = Utc::now();
                let status_json = serde_json::to_string(&AgentStatus::Idle)?;
                tx.execute(
                    "UPDATE agents SET status_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
                    params![status_json, now.to_rfc3339(), agent_id],
                )?;
                sync_turn_lifecycle_for_status_in_tx(
                    &tx,
                    agent_id,
                    &AgentStatus::Idle,
                    now.timestamp_millis(),
                    0,
                    "",
                )?;
            }
            let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
            let mut ag = tx
                .query_row(&sql, params![agent_id], map_agent_row)
                .optional()?;
            if let Some(ref mut a) = ag {
                a.queued_prompts = load_queued_prompts_for_agent(&tx, &a.agent_id)?;
                a.foreground_started_at_ms =
                    load_foreground_started_at_ms_conn(&tx, &a.agent_id, &a.status);
            }
            post_updated = ag;
        }

        tx.commit()?;
        Ok(PlanApprovalCommitOutcome::Committed {
            pre_updated,
            resolved_event,
            post_updated,
        })
    }
    /// Returns the durable terminal decision recorded for `(agent_id, request_id)` in
    /// `resolved_permission_requests` (primary) or `timeline_events` (`permission_resolved`
    /// fallback), or `Ok(None)` if no terminal resolution exists (R23-02).
    pub fn get_resolved_permission_decision(
        &self,
        agent_id: &str,
        request_id: &str,
    ) -> Result<Option<String>, StoreError> {
        let conn = self.read_conn()?;
        if let Ok(Some(decision)) = conn
            .query_row(
                "SELECT decision FROM resolved_permission_requests
                 WHERE agent_id = ?1 AND request_id = ?2
                 LIMIT 1",
                params![agent_id, request_id],
                |r| r.get::<_, String>(0),
            )
            .optional()
        {
            let trimmed = decision.trim();
            if !trimmed.is_empty() {
                return Ok(Some(trimmed.to_string()));
            }
        }
        if let Ok(mut stmt) = conn.prepare(
            "SELECT payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'permission_resolved'
             ORDER BY seq DESC",
        ) && let Ok(rows) = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
        {
            for raw in rows.flatten() {
                if let Ok(TimelinePayload::PermissionResolved {
                    request_id: rid,
                    decision,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&raw)
                    && rid == request_id
                {
                    let trimmed = decision.trim();
                    if !trimmed.is_empty() {
                        return Ok(Some(trimmed.to_string()));
                    }
                }
            }
        }
        Ok(None)
    }
    /// Lists persisted pending permission gates (filtered by `agent_id` when `Some`) in FIFO order
    /// for daemon startup & provider cold-reattach hydration (R20-03 / R21-04).
    ///
    /// Cross-checks `resolved_permission_requests` AND `timeline_events` (`permission_resolved`) so
    /// an already-settled permission request can NEVER be resurrected on startup even after a
    /// partial crash.
    pub fn list_pending_permission_requests(
        &self,
        agent_id: Option<&str>,
    ) -> Result<Vec<StoredPendingPermissionRequest>, StoreError> {
        let conn = self.read_conn()?;
        let mut raw_rows = Vec::new();
        if let Some(aid) = agent_id {
            let mut stmt = conn.prepare(
                "SELECT agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                        provider_rpc_id_json, provider_routing_json, summary_json, created_at
                 FROM pending_permission_requests
                 WHERE agent_id = ?1
                 ORDER BY created_at ASC, rowid ASC",
            )?;
            let rows = stmt.query_map(params![aid], |r| {
                Ok(StoredPendingPermissionRequest {
                    agent_id: r.get(0)?,
                    request_id: r.get(1)?,
                    shim_generation_id: r.get(2)?,
                    source_shim_seq: r.get::<_, i64>(3)?.max(0) as u64,
                    turn_id: r.get(4)?,
                    provider_rpc_id_json: r.get(5)?,
                    provider_routing_json: r.get(6)?,
                    summary_json: r.get(7)?,
                    created_at: r.get(8)?,
                })
            })?;
            for row in rows {
                raw_rows.push(row?);
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                        provider_rpc_id_json, provider_routing_json, summary_json, created_at
                 FROM pending_permission_requests
                 ORDER BY created_at ASC, rowid ASC",
            )?;
            let rows = stmt.query_map([], |r| {
                Ok(StoredPendingPermissionRequest {
                    agent_id: r.get(0)?,
                    request_id: r.get(1)?,
                    shim_generation_id: r.get(2)?,
                    source_shim_seq: r.get::<_, i64>(3)?.max(0) as u64,
                    turn_id: r.get(4)?,
                    provider_rpc_id_json: r.get(5)?,
                    provider_routing_json: r.get(6)?,
                    summary_json: r.get(7)?,
                    created_at: r.get(8)?,
                })
            })?;
            for row in rows {
                raw_rows.push(row?);
            }
        }
        let mut resolved_cache: HashMap<String, std::collections::HashSet<String>> = HashMap::new();
        let mut out = Vec::with_capacity(raw_rows.len());
        for row in raw_rows {
            let resolved_set = resolved_cache
                .entry(row.agent_id.clone())
                .or_insert_with(|| {
                    Self::collect_resolved_permission_ids_for_agent(&conn, &row.agent_id)
                });
            if resolved_set.contains(&row.request_id) {
                continue;
            }
            out.push(row);
        }
        Ok(out)
    }
    /// Lists resolved permission identities retained for the active `shim_generation_id` (capped to
    /// the latest 4,096 rows per generation) so lagged-cursor replays reuse the original Orbit
    /// `request_id` and skip reopening resolved gates (R21-03).
    pub fn list_resolved_permission_requests_for_generation(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
    ) -> Result<Vec<StoredResolvedPermissionRequest>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                    provider_rpc_id_json, decision, resolved_at
             FROM resolved_permission_requests
             WHERE agent_id = ?1
               AND (shim_generation_id = ?2 OR shim_generation_id = '' OR ?2 = '')
             ORDER BY rowid DESC
             LIMIT 4096",
        )?;
        let rows = stmt.query_map(params![agent_id, shim_generation_id], |r| {
            Ok(StoredResolvedPermissionRequest {
                agent_id: r.get(0)?,
                request_id: r.get(1)?,
                shim_generation_id: r.get(2)?,
                source_shim_seq: r.get::<_, i64>(3)?.max(0) as u64,
                turn_id: r.get(4)?,
                provider_rpc_id_json: r.get(5)?,
                decision: r.get(6)?,
                resolved_at: r.get(7)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
    /// Atomically commits a peer-delivered permission resolution in ONE SQLite transaction
    /// (R21-03 / R21-04):
    /// 1. Records the terminal `(shim_generation_id, source_shim_seq, provider_rpc_id_json) ->
    ///    request_id` identity in `resolved_permission_requests` (so lagged-cursor replays reuse
    ///    the original ID without reopening a gate);
    /// 2. Deletes the active row from `pending_permission_requests` (propagating ANY error!);
    /// 3. Appends `TimelinePayload::PermissionResolved` (exact `request_id` idempotent);
    /// 4. Optionally clears `AttentionState::Permission -> AttentionState::None` on `agents`.
    ///
    /// If ANY step fails, the ENTIRE transaction rolls back and returns `Err(StoreError)`.
    #[allow(clippy::too_many_arguments)]
    pub fn commit_permission_resolution_atomic(
        &self,
        agent_id: &str,
        request_id: &str,
        decision: &str,
        fallback_shim_gen: &str,
        fallback_shim_seq: u64,
        fallback_rpc_id_json: &str,
        clear_attention: bool,
    ) -> Result<(TimelineEvent, bool, Option<AgentSummary>), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        let existing: Option<(String, u64, Option<String>, String)> = tx
            .query_row(
                "SELECT shim_generation_id, source_shim_seq, turn_id, provider_rpc_id_json
                 FROM pending_permission_requests
                 WHERE agent_id = ?1 AND request_id = ?2",
                params![agent_id, request_id],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, i64>(1)?.max(0) as u64,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                    ))
                },
            )
            .optional()?;

        let (eff_gen, eff_sseq, eff_tid, eff_rpc_json) = match existing {
            Some((g, s, t, r)) => (
                if !g.is_empty() {
                    g
                } else {
                    fallback_shim_gen.to_string()
                },
                if s > 0 { s } else { fallback_shim_seq },
                t,
                if r != "null" && !r.is_empty() {
                    r
                } else {
                    fallback_rpc_id_json.to_string()
                },
            ),
            None => (
                fallback_shim_gen.to_string(),
                fallback_shim_seq,
                None,
                fallback_rpc_id_json.to_string(),
            ),
        };
        let resolved_at = Utc::now().to_rfc3339();

        tx.execute(
            "INSERT INTO resolved_permission_requests
                (agent_id, request_id, shim_generation_id, source_shim_seq, turn_id,
                 provider_rpc_id_json, decision, resolved_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(agent_id, request_id) DO UPDATE SET
                shim_generation_id = CASE
                    WHEN excluded.shim_generation_id != '' THEN excluded.shim_generation_id
                    ELSE resolved_permission_requests.shim_generation_id
                END,
                source_shim_seq = CASE
                    WHEN excluded.source_shim_seq > 0 THEN excluded.source_shim_seq
                    ELSE resolved_permission_requests.source_shim_seq
                END,
                turn_id = COALESCE(excluded.turn_id, resolved_permission_requests.turn_id),
                provider_rpc_id_json = CASE
                    WHEN excluded.provider_rpc_id_json != 'null' THEN excluded.provider_rpc_id_json
                    ELSE resolved_permission_requests.provider_rpc_id_json
                END,
                decision = excluded.decision,
                resolved_at = excluded.resolved_at",
            params![
                agent_id,
                request_id,
                eff_gen,
                eff_sseq as i64,
                eff_tid,
                eff_rpc_json,
                decision,
                resolved_at,
            ],
        )?;

        tx.execute(
            "DELETE FROM pending_permission_requests WHERE agent_id = ?1 AND request_id = ?2",
            params![agent_id, request_id],
        )?;

        let agent_exists: bool = tx
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM agents WHERE agent_id = ?1)",
                params![agent_id],
                |r| r.get(0),
            )
            .unwrap_or(false);
        let (ev, mutated) = if agent_exists {
            self.append_timeline_event_in_tx(
                &tx,
                agent_id,
                1,
                eff_tid.as_deref(),
                TimelinePayload::PermissionResolved {
                    request_id: request_id.to_string(),
                    decision: decision.to_string(),
                },
            )?
        } else {
            (
                TimelineEvent {
                    seq: 0,
                    epoch: 1,
                    agent_id: agent_id.to_string(),
                    turn_id: eff_tid.clone(),
                    timestamp: Utc::now(),
                    payload: TimelinePayload::PermissionResolved {
                        request_id: request_id.to_string(),
                        decision: decision.to_string(),
                    },
                },
                false,
            )
        };

        let mut updated_agent: Option<AgentSummary> = None;
        if clear_attention {
            let cur_attn: Option<String> = tx
                .query_row(
                    "SELECT attention_state FROM agents WHERE agent_id = ?1",
                    params![agent_id],
                    |r| r.get(0),
                )
                .optional()?;
            if cur_attn.as_deref() == Some("permission") {
                tx.execute(
                    "UPDATE agents SET attention_state = 'none' WHERE agent_id = ?1",
                    params![agent_id],
                )?;
                let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
                if let Some(mut ag) = tx
                    .query_row(&sql, params![agent_id], map_agent_row)
                    .optional()?
                {
                    ag.queued_prompts = load_queued_prompts_for_agent(&tx, &ag.agent_id)?;
                    ag.foreground_started_at_ms =
                        load_foreground_started_at_ms_conn(&tx, &ag.agent_id, &ag.status);
                    updated_agent = Some(ag);
                }
            }
        }

        tx.commit()?;
        Ok((ev, mutated, updated_agent))
    }
    /// Removes a single resolved pending permission gate after the provider confirms wire delivery
    /// (R20-03).
    pub fn delete_pending_permission_request(
        &self,
        agent_id: &str,
        request_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let n = conn.execute(
            "DELETE FROM pending_permission_requests WHERE agent_id = ?1 AND request_id = ?2",
            params![agent_id, request_id],
        )?;
        Ok(n > 0)
    }
    /// Clears all persisted pending and resolved permission records for an agent whose session/shim
    /// was confirmed dead, explicitly stopped, deleted, or freshly started (R20-03 / R21-03).
    pub fn clear_pending_permission_requests_for_agent(
        &self,
        agent_id: &str,
    ) -> Result<usize, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let n = tx.execute(
            "DELETE FROM pending_permission_requests WHERE agent_id = ?1",
            params![agent_id],
        )?;
        let _ = tx.execute(
            "DELETE FROM resolved_permission_requests WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.commit()?;
        Ok(n)
    }
}
