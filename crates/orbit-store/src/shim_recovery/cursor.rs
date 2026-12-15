//! Persisted shim cursor, generation, and instance bindings.

use chrono::Utc;
use orbit_protocol::TimelinePayload;
use rusqlite::{OptionalExtension, params};

use crate::{OrbitStore, StoreError};

impl OrbitStore {
    pub fn get_agent_shim_cursor(&self, agent_id: &str) -> Option<u64> {
        let key = format!("shim_cursor:{agent_id}");
        let conn = self.read_conn().ok()?;
        let raw: Option<String> = conn
            .query_row(
                "SELECT value_json FROM host_kv WHERE key = ?1",
                params![key],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten();
        raw.and_then(|s| serde_json::from_str::<u64>(&s).ok())
    }
    pub fn set_agent_shim_cursor(&self, agent_id: &str, seq: u64) -> Result<(), StoreError> {
        let key = format!("shim_cursor:{agent_id}");
        let val = serde_json::to_string(&seq)?;
        let now_ms = Utc::now().timestamp_millis();
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO host_kv (key, value_json, updated_at_ms)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = excluded.updated_at_ms",
            params![key, val, now_ms],
        )?;
        Ok(())
    }
    pub fn clear_agent_shim_cursor(&self, agent_id: &str) -> Result<(), StoreError> {
        let key = format!("shim_cursor:{agent_id}");
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute("DELETE FROM host_kv WHERE key = ?1", params![key])?;
        Ok(())
    }
    /// Reads both the persisted shim cursor and `shim_cursor_generation` for `agent_id` (R14-03).
    pub fn get_agent_shim_cursor_with_generation(&self, agent_id: &str) -> (Option<u64>, String) {
        let key = format!("shim_cursor:{agent_id}");
        let Ok(conn) = self.read_conn() else {
            return (None, String::new());
        };
        let gen_id: String = conn
            .query_row(
                "SELECT COALESCE(shim_cursor_generation, '') FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten()
            .unwrap_or_default();
        let seq = conn
            .query_row(
                "SELECT value_json FROM host_kv WHERE key = ?1",
                params![key],
                |r| r.get::<_, String>(0),
            )
            .optional()
            .ok()
            .flatten()
            .and_then(|s| serde_json::from_str::<u64>(&s).ok());
        (seq, gen_id)
    }
    /// Atomically binds `agent_id` to a brand-new shim generation and clears its shim cursor to 0
    /// inside ONE SQLite transaction so any late shutdown/flush snapshot from an older shim
    /// generation is strictly rejected (R14-03).
    pub fn reset_agent_shim_generation(
        &self,
        agent_id: &str,
        new_generation_id: &str,
    ) -> Result<(), StoreError> {
        self.reset_agent_shim_generation_with_instance(agent_id, new_generation_id, "")
    }
    /// Variant of [`Self::reset_agent_shim_generation`] that also records the physical
    /// `shim_instance_id` of the newly spawned shim process inside the same transaction (R27-03).
    pub fn reset_agent_shim_generation_with_instance(
        &self,
        agent_id: &str,
        new_generation_id: &str,
        new_instance_id: &str,
    ) -> Result<(), StoreError> {
        let key = format!("shim_cursor:{agent_id}");
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute(
            "UPDATE agents SET shim_cursor_generation = ?1, shim_instance_id = ?2 WHERE agent_id = ?3",
            params![new_generation_id, new_instance_id, agent_id],
        )?;
        tx.execute("DELETE FROM host_kv WHERE key = ?1", params![key])?;
        // R15-01: A brand-new shim generation starts with fresh driver queues; clear any stale
        // deferred prompts left behind by a previously exited shim so a future cold reattach on
        // the new shim never resurrects prompts from the dead generation.
        tx.execute(
            "DELETE FROM driver_deferred_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.commit()?;
        Ok(())
    }
    /// Reads the persisted physical `shim_instance_id` bound to `agent_id`, if any (R27-03).
    pub fn get_agent_shim_instance_id(&self, agent_id: &str) -> String {
        let Ok(conn) = self.read_conn() else {
            return String::new();
        };
        conn.query_row(
            "SELECT COALESCE(shim_instance_id, '') FROM agents WHERE agent_id = ?1",
            params![agent_id],
            |r| r.get::<_, String>(0),
        )
        .optional()
        .ok()
        .flatten()
        .unwrap_or_default()
    }
    /// Persists the verified physical `shim_instance_id` for `agent_id` when `shim_cursor_generation`
    /// matches `expected_generation_id` (R27-03).
    pub fn set_agent_shim_instance_id_for_generation(
        &self,
        agent_id: &str,
        expected_generation_id: &str,
        shim_instance_id: &str,
    ) -> Result<(), StoreError> {
        if shim_instance_id.trim().is_empty() {
            return Ok(());
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE agents SET shim_instance_id = ?1
             WHERE agent_id = ?2 AND COALESCE(shim_cursor_generation, '') = ?3",
            params![shim_instance_id, agent_id, expected_generation_id],
        )?;
        Ok(())
    }
    /// Ensures a reattaching shim inherits its persisted `shim_cursor_generation` (or promotes a
    /// legacy empty generation to `fallback_generation_id` without clearing the cursor) inside ONE
    /// SQLite transaction, returning `(existing_cursor, effective_generation_id)` (R14-03).
    pub fn ensure_agent_shim_generation(
        &self,
        agent_id: &str,
        fallback_generation_id: &str,
    ) -> Result<(Option<u64>, String), StoreError> {
        let key = format!("shim_cursor:{agent_id}");
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let existing_gen: Option<String> = tx
            .query_row(
                "SELECT COALESCE(shim_cursor_generation, '') FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        let effective_gen = match existing_gen {
            Some(g) if !g.is_empty() => g,
            Some(_) => {
                tx.execute(
                    "UPDATE agents SET shim_cursor_generation = ?1 WHERE agent_id = ?2",
                    params![fallback_generation_id, agent_id],
                )?;
                fallback_generation_id.to_string()
            }
            None => fallback_generation_id.to_string(),
        };
        let seq = tx
            .query_row(
                "SELECT value_json FROM host_kv WHERE key = ?1",
                params![key],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .and_then(|s| serde_json::from_str::<u64>(&s).ok());
        tx.commit()?;
        Ok((seq, effective_gen))
    }
    pub(crate) fn set_agent_shim_cursor_for_generation_in_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        expected_generation_id: &str,
        seq: u64,
    ) -> Result<bool, StoreError> {
        let key = format!("shim_cursor:{agent_id}");
        let val = serde_json::to_string(&seq)?;
        let now_ms = Utc::now().timestamp_millis();
        let current_gen: Option<String> = tx
            .query_row(
                "SELECT COALESCE(shim_cursor_generation, '') FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        let Some(current_gen) = current_gen else {
            return Ok(false);
        };
        if current_gen != expected_generation_id {
            return Ok(false);
        }
        let current_seq = tx
            .query_row(
                "SELECT value_json FROM host_kv WHERE key = ?1",
                params![key],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .and_then(|s| serde_json::from_str::<u64>(&s).ok())
            .unwrap_or(0);
        if current_seq >= seq {
            return Ok(false);
        }
        tx.execute(
            "INSERT INTO host_kv (key, value_json, updated_at_ms)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = excluded.updated_at_ms",
            params![key, val, now_ms],
        )?;
        // R21-05 / N22-01: Whenever the continuous confirmed cursor advances cleanly on a known
        // shim generation, backfill `(source_shim_gen, source_shim_seq)` ONLY on still-open
        // (`streaming = true`) unsequenced (`source_shim_seq = 0`) legacy `assistant_message` rows
        // using the dedicated partial index `idx_timeline_events_unseq_open_assistant`, completely
        // skipping already-finalized legacy history so cursor advancement stays O(open_segments).
        if !expected_generation_id.is_empty() && seq > 0 {
            let unseq_open_seqs: Vec<i64> = {
                let mut stmt = tx.prepare_cached(
                    "SELECT seq, payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'assistant_message'
                       AND source_shim_seq = 0
                       AND json_extract(payload_json, '$.streaming') = 1",
                )?;
                let mut hits = Vec::new();
                let rows = stmt.query_map(params![agent_id], |r| {
                    Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
                })?;
                for row in rows.flatten() {
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        streaming: true,
                        ..
                    }) = serde_json::from_str::<TimelinePayload>(&row.1)
                        && !item_id.ends_with("__reconcile_replay")
                    {
                        let is_ambig: bool = tx
                            .query_row(
                                "SELECT EXISTS(
                                    SELECT 1 FROM ambiguous_legacy_segments
                                    WHERE agent_id = ?1 AND item_id = ?2
                                )",
                                params![agent_id, item_id],
                                |r| r.get(0),
                            )
                            .unwrap_or(false);
                        if !is_ambig {
                            hits.push(row.0);
                        }
                    }
                }
                hits
            };
            for row_seq in unseq_open_seqs {
                tx.execute(
                    "UPDATE timeline_events
                     SET source_shim_seq = ?1, source_shim_gen = ?2
                     WHERE agent_id = ?3 AND seq = ?4 AND source_shim_seq = 0",
                    params![seq as i64, expected_generation_id, agent_id, row_seq],
                )?;
            }
            // R34-01: Prune resolved JSON-RPC bindings strictly AFTER the continuous confirmed
            // shim cursor advances past `resolved_at_shim_seq` AND zero unrecovered frame gaps
            // remain for the generation / turn (so gap-affected turns & in-flight control RPCs
            // retain authoritative RPC ownership across every cold reattach & gap rebuild).
            tx.execute(
                "DELETE FROM shim_rpc_bindings
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND resolved_at_shim_seq > 0
                   AND resolved_at_shim_seq <= ?3
                   AND (
                       (kind = 'control' AND NOT EXISTS (
                           SELECT 1 FROM unrecovered_turn_frame_gaps g
                           WHERE g.agent_id = shim_rpc_bindings.agent_id
                             AND g.shim_generation_id = shim_rpc_bindings.shim_generation_id
                       ))
                       OR (kind = 'prompt' AND NOT EXISTS (
                           SELECT 1 FROM unrecovered_turn_frame_gaps g
                           WHERE g.agent_id = shim_rpc_bindings.agent_id
                             AND g.shim_generation_id = shim_rpc_bindings.shim_generation_id
                             AND (shim_rpc_bindings.turn_id = '' OR g.turn_id = shim_rpc_bindings.turn_id)
                       ))
                   )",
                params![agent_id, expected_generation_id, seq as i64],
            )?;
        }
        Ok(true)
    }
    /// Conditionally advances `agent_id`'s shim cursor to `seq` inside ONE SQLite transaction
    /// ONLY when `agents.shim_cursor_generation == expected_generation_id` AND the persisted
    /// cursor is strictly `< seq` (R14-03). Returns `Ok(true)` when advanced, `Ok(false)` when
    /// rejected due to generation mismatch or non-advancing sequence.
    pub fn set_agent_shim_cursor_for_generation(
        &self,
        agent_id: &str,
        expected_generation_id: &str,
        seq: u64,
    ) -> Result<bool, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let advanced = Self::set_agent_shim_cursor_for_generation_in_tx(
            &tx,
            agent_id,
            expected_generation_id,
            seq,
        )?;
        if advanced {
            tx.commit()?;
        }
        Ok(advanced)
    }
}
