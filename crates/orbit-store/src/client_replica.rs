//! Multi-host client replica cache, host profiles, projects, thread prefs, and durable outbox.

use std::collections::{HashMap, HashSet};

use chrono::{DateTime, Utc};
use orbit_protocol::{AgentSummary, TimelineEvent, TimelineOutlinePrompt, WorkspaceSummary};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};

use crate::{
    OrbitStore, StoreError, coalesce_key, max_opt_utc, parse_ts_opt,
    patch_agent_message_delivery_in_table, payload_event_type, query_coalesce_boundary_seq, search,
};

/// Extra host configuration metadata persisted alongside `StoredHostProfile`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct StoredHostMeta {
    #[serde(default)]
    pub custom_name: Option<String>,
    #[serde(default)]
    pub ssh_alias: Option<String>,
    #[serde(default)]
    pub route_mode: Option<String>,
    #[serde(default)]
    pub remote_daemon_port: Option<u16>,
    #[serde(default)]
    pub custom_direct_endpoint: Option<String>,
    #[serde(default)]
    pub pairing_secret_updated_at_ms: i64,
    /// Peer `host_id`s able to bridge to this host (e.g. for LAN-isolated nodes).
    #[serde(default)]
    pub bridge_host_ids: Vec<String>,
}

fn default_true() -> bool {
    true
}

/// Persisted remote/local host profile stored in the client's local SQLite replica.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StoredHostProfile {
    pub host_id: String,
    pub display_name: String,
    pub daemon_pubkey_b64: String,
    pub direct_endpoints: Vec<String>,
    pub relay_url: Option<String>,
    #[serde(default)]
    pub pairing_secret: String,
    #[serde(default = "default_true")]
    pub mesh_participate: bool,
    #[serde(default)]
    pub meta: StoredHostMeta,
}

/// Persisted multi-directory Project (`1 primary cwd + 0..N extra_dirs`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StoredClientProject {
    pub project_id: String,
    pub host_id: String,
    pub name: String,
    pub directories: Vec<String>,
    pub updated_at_ms: i64,
}

/// Persisted per-thread client UI state (`seen_seq`, pinned status & ordering).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientThreadPref {
    pub host_id: String,
    pub agent_id: String,
    pub seen_seq: u64,
    pub is_pinned: bool,
    pub pinned_order: i64,
    pub updated_at_ms: i64,
}

#[derive(Debug)]
pub struct PendingOutboxEntry {
    pub id: i64,
    pub host_id: String,
    pub payload_json: String,
    pub created_at_ms: i64,
    pub attempts: u32,
    pub last_error: Option<String>,
}

impl OrbitStore {
    pub fn enqueue_pending_outbox(
        &self,
        host_id: &str,
        payload_json: &str,
    ) -> Result<i64, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let count: i64 = tx.query_row(
            "SELECT COUNT(*) FROM client_pending_outbox WHERE host_id=?1",
            [host_id],
            |row| row.get(0),
        )?;
        if count >= 100 {
            return Err(StoreError::InvalidArgument(
                "host outbox is full (100 pending messages)".into(),
            ));
        }
        let stored = self
            .secrets
            .seal(&format!("outbox/{host_id}"), payload_json)?;
        tx.execute("INSERT INTO client_pending_outbox(host_id,payload_json,created_at_ms) VALUES(?1,?2,?3)",params![host_id,stored,Utc::now().timestamp_millis()])?;
        let id = tx.last_insert_rowid();
        tx.commit()?;
        Ok(id)
    }
    pub fn has_pending_outbox(&self, host_id: &str) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        Ok(conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM client_pending_outbox WHERE host_id=?1)",
            [host_id],
            |r| r.get(0),
        )?)
    }
    pub fn list_pending_outbox(
        &self,
        host_id: &str,
    ) -> Result<Vec<PendingOutboxEntry>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare("SELECT id,payload_json,created_at_ms,attempts,last_error FROM client_pending_outbox WHERE host_id=?1 ORDER BY id")?;
        let mut rows = stmt.query([host_id])?;
        let mut entries = Vec::new();
        while let Some(row) = rows.next()? {
            entries.push(PendingOutboxEntry {
                id: row.get(0)?,
                host_id: host_id.to_owned(),
                payload_json: self
                    .secrets
                    .open(&format!("outbox/{host_id}"), &row.get::<_, String>(1)?)?,
                created_at_ms: row.get(2)?,
                attempts: row.get(3)?,
                last_error: row.get(4)?,
            });
        }
        Ok(entries)
    }
    pub fn remove_pending_outbox(&self, id: i64) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute("DELETE FROM client_pending_outbox WHERE id=?1", [id])?;
        Ok(())
    }
    pub fn mark_outbox_attempt(&self, id: i64, err: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE client_pending_outbox SET attempts=attempts+1,last_error=?2 WHERE id=?1",
            params![id, err],
        )?;
        Ok(())
    }
    pub fn prune_stale_outbox(&self, max_age_ms: i64) -> Result<usize, StoreError> {
        if max_age_ms < 0 {
            return Err(StoreError::InvalidArgument(
                "negative outbox retention".into(),
            ));
        }
        let cutoff = Utc::now().timestamp_millis().saturating_sub(max_age_ms);
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        Ok(conn.execute(
            "DELETE FROM client_pending_outbox WHERE created_at_ms < ?1",
            [cutoff],
        )?)
    }
    pub fn cloud_dirty_revision(&self) -> Result<Option<i64>, StoreError> {
        let conn = self.read_conn()?;
        Ok(conn.query_row("SELECT updated_at_ms FROM client_kv WHERE key='cloud_sync_dirty' AND value_json='true'", [], |r|r.get(0)).optional()?)
    }
    /// Clear only the exact generation that was included in a successful sync.
    pub fn clear_cloud_dirty_revision(&self, revision: i64) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute("UPDATE client_kv SET value_json='false' WHERE key='cloud_sync_dirty' AND updated_at_ms=?1",[revision])?;
        Ok(())
    }

    /// Shared transactional upsert for one replica timeline event scoped strictly to `(host_id, agent_id)`.
    fn upsert_replica_timeline_event_in_tx(
        tx: &rusqlite::Transaction<'_>,
        resolved_host: &str,
        ev: &TimelineEvent,
    ) -> Result<(), StoreError> {
        let seq_i64 = i64::try_from(ev.seq)
            .map_err(|_| StoreError::InvalidArgument("sequence number exceeds i64".into()))?;
        let payload_json = serde_json::to_string(&ev.payload)?;
        let ts_str = ev.timestamp.to_rfc3339();
        let event_type = payload_event_type(&ev.payload);
        let ckey = coalesce_key(&ev.payload);

        if let Some(ref key_val) = ckey {
            let boundary_seq = query_coalesce_boundary_seq(
                tx,
                Some(resolved_host),
                &ev.agent_id,
                &ev.payload,
                Some(ev.seq),
            )?;
            let superseded_rowids: Vec<i64> = {
                let mut sel_stmt = tx.prepare_cached(
                    "SELECT rowid FROM client_replica_events
                     WHERE host_id = ?1 AND agent_id = ?2 AND seq > ?3 AND seq < ?4 AND coalesce_key = ?5",
                )?;
                let rows = sel_stmt.query_map(
                    params![resolved_host, ev.agent_id, boundary_seq, seq_i64, key_val],
                    |r| r.get::<_, i64>(0),
                )?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            if !superseded_rowids.is_empty() {
                search::delete_replica_fts_by_rowids(tx, &superseded_rowids)?;
                {
                    let mut del_stmt = tx.prepare_cached(
                        "DELETE FROM client_replica_events
                         WHERE host_id = ?1 AND agent_id = ?2 AND seq > ?3 AND seq < ?4 AND coalesce_key = ?5",
                    )?;
                    del_stmt.execute(params![
                        resolved_host,
                        ev.agent_id,
                        boundary_seq,
                        seq_i64,
                        key_val
                    ])?;
                }
            }
        }

        patch_agent_message_delivery_in_table(tx, Some(resolved_host), &ev.agent_id, &ev.payload)?;

        let existing_rowid: Option<i64> = {
            let mut rid_stmt = tx.prepare_cached(
                "SELECT rowid FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2 AND seq = ?3",
            )?;
            rid_stmt
                .query_row(params![resolved_host, ev.agent_id, seq_i64], |r| r.get(0))
                .optional()?
        };
        if let Some(rowid) = existing_rowid {
            search::delete_replica_fts_by_rowids(tx, &[rowid])?;
        }
        {
            let mut ins_stmt = tx.prepare_cached(
                "INSERT INTO client_replica_events (host_id, agent_id, seq, epoch, turn_id, timestamp, payload_json, event_type, coalesce_key)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                 ON CONFLICT(host_id, agent_id, seq) DO UPDATE SET
                    payload_json = excluded.payload_json,
                    event_type = excluded.event_type,
                    coalesce_key = excluded.coalesce_key",
            )?;
            ins_stmt.execute(params![
                resolved_host,
                ev.agent_id,
                seq_i64,
                ev.epoch,
                ev.turn_id,
                ts_str,
                payload_json,
                event_type,
                ckey.as_deref()
            ])?;
        }
        let rowid = existing_rowid.unwrap_or_else(|| tx.last_insert_rowid());
        search::sync_replica_fts_insert(tx, rowid, resolved_host, &ev.agent_id, &ev.payload)?;
        Ok(())
    }

    /// Resolve the best-effort `host_id` for legacy non-host-scoped replica cursor APIs.
    fn resolve_legacy_replica_host_id(
        conn: &rusqlite::Connection,
        agent_id: &str,
    ) -> Result<String, StoreError> {
        if let Some(h) = conn
            .prepare_cached(
                "SELECT host_id FROM client_replica_agents WHERE agent_id = ?1 LIMIT 1",
            )?
            .query_row(params![agent_id], |r| r.get::<_, String>(0))
            .optional()?
        {
            return Ok(h);
        }
        if let Some(h) = conn
            .prepare_cached(
                "SELECT host_id FROM client_replica_events WHERE agent_id = ?1 LIMIT 1",
            )?
            .query_row(params![agent_id], |r| r.get::<_, String>(0))
            .optional()?
        {
            return Ok(h);
        }
        if let Some(h) = conn
            .prepare_cached(
                "SELECT host_id FROM client_replica_cursors WHERE agent_id = ?1 LIMIT 1",
            )?
            .query_row(params![agent_id], |r| r.get::<_, String>(0))
            .optional()?
        {
            return Ok(h);
        }
        Ok(String::new())
    }

    /// Upsert a server-sequenced timeline event into a client's local SQLite replica cache (`0ms` instant load).
    pub fn upsert_replica_timeline_event(&self, ev: &TimelineEvent) -> Result<(), StoreError> {
        self.upsert_replica_timeline_event_for_host("", ev)
    }

    /// Host-aware variant of `upsert_replica_timeline_event` that tags both `client_replica_events`
    /// and the FTS5 index with `host_id`.
    pub fn upsert_replica_timeline_event_for_host(
        &self,
        host_id: &str,
        ev: &TimelineEvent,
    ) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let resolved_host = search::resolve_replica_host_id(&tx, host_id, &ev.agent_id);
        Self::upsert_replica_timeline_event_in_tx(&tx, &resolved_host, ev)?;
        tx.commit()?;
        Ok(())
    }

    /// Batch-upsert a page of replica timeline events in a single SQLite transaction.
    pub fn upsert_replica_timeline_events_batch(
        &self,
        events: &[TimelineEvent],
    ) -> Result<(), StoreError> {
        self.upsert_replica_timeline_events_batch_for_host("", events)
    }

    /// Host-aware batch-upsert of replica timeline events in a single SQLite transaction.
    pub fn upsert_replica_timeline_events_batch_for_host(
        &self,
        host_id: &str,
        events: &[TimelineEvent],
    ) -> Result<(), StoreError> {
        if events.is_empty() {
            return Ok(());
        }
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        if !host_id.is_empty() {
            for ev in events {
                Self::upsert_replica_timeline_event_in_tx(&tx, host_id, ev)?;
            }
        } else {
            let mut host_cache: HashMap<&str, String> = HashMap::new();
            for ev in events {
                let resolved_host = host_cache
                    .entry(ev.agent_id.as_str())
                    .or_insert_with(|| search::resolve_replica_host_id(&tx, "", &ev.agent_id));
                Self::upsert_replica_timeline_event_in_tx(&tx, resolved_host, ev)?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub fn get_replica_contiguous_seq(&self, agent_id: &str) -> Result<u64, StoreError> {
        let conn = self.read_conn()?;
        let resolved = Self::resolve_legacy_replica_host_id(&conn, agent_id)?;
        let seq: Option<i64> = conn
            .query_row(
                "SELECT contiguous_seq
                 FROM client_replica_cursors
                 WHERE agent_id = ?1
                 ORDER BY CASE WHEN host_id = ?2 THEN 0 ELSE 1 END
                 LIMIT 1",
                params![agent_id, resolved],
                |r| r.get(0),
            )
            .optional()?;
        Ok(seq.unwrap_or(0).max(0) as u64)
    }

    pub fn get_replica_contiguous_seq_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<u64, StoreError> {
        let conn = self.read_conn()?;
        let seq: Option<i64> = conn
            .query_row(
                "SELECT contiguous_seq
                 FROM client_replica_cursors
                 WHERE host_id = ?1 AND agent_id = ?2",
                params![host_id, agent_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(seq.unwrap_or(0).max(0) as u64)
    }

    pub fn get_replica_has_older(&self, agent_id: &str) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let resolved = Self::resolve_legacy_replica_host_id(&conn, agent_id)?;
        let res: Option<i64> = conn
            .query_row(
                "SELECT has_older
                 FROM client_replica_cursors
                 WHERE agent_id = ?1
                 ORDER BY CASE WHEN host_id = ?2 THEN 0 ELSE 1 END
                 LIMIT 1",
                params![agent_id, resolved],
                |r| r.get(0),
            )
            .optional()?;
        Ok(res.is_some_and(|v| v != 0))
    }

    pub fn get_replica_has_older_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let res: Option<i64> = conn
            .query_row(
                "SELECT has_older
                 FROM client_replica_cursors
                 WHERE host_id = ?1 AND agent_id = ?2",
                params![host_id, agent_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(res.is_some_and(|v| v != 0))
    }

    pub fn set_replica_has_older(&self, agent_id: &str, has_older: bool) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let resolved = Self::resolve_legacy_replica_host_id(&tx, agent_id)?;
        tx.execute(
            "INSERT INTO client_replica_cursors (host_id, agent_id, contiguous_seq, has_older)
             VALUES (?1, ?2, 0, ?3)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET has_older = excluded.has_older",
            params![resolved, agent_id, i32::from(has_older)],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn set_replica_has_older_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        has_older: bool,
    ) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        conn.execute(
            "INSERT INTO client_replica_cursors (host_id, agent_id, contiguous_seq, has_older)
             VALUES (?1, ?2, 0, ?3)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET has_older = excluded.has_older",
            params![host_id, agent_id, i32::from(has_older)],
        )?;
        Ok(())
    }

    pub fn set_replica_contiguous_seq(&self, agent_id: &str, seq: u64) -> Result<(), StoreError> {
        let seq_i64 = i64::try_from(seq)
            .map_err(|_| StoreError::InvalidArgument("contiguous_seq exceeds i64".into()))?;
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let resolved = Self::resolve_legacy_replica_host_id(&tx, agent_id)?;
        tx.execute(
            "INSERT INTO client_replica_cursors (host_id, agent_id, contiguous_seq)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET contiguous_seq = excluded.contiguous_seq",
            params![resolved, agent_id, seq_i64],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn set_replica_contiguous_seq_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        seq: u64,
    ) -> Result<(), StoreError> {
        let seq_i64 = i64::try_from(seq)
            .map_err(|_| StoreError::InvalidArgument("contiguous_seq exceeds i64".into()))?;
        let conn = self.write_conn()?;
        conn.execute(
            "INSERT INTO client_replica_cursors (host_id, agent_id, contiguous_seq)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET contiguous_seq = excluded.contiguous_seq",
            params![host_id, agent_id, seq_i64],
        )?;
        Ok(())
    }

    pub fn clear_replica_contiguous_seq(&self, agent_id: &str) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let resolved = Self::resolve_legacy_replica_host_id(&tx, agent_id)?;
        tx.execute(
            "DELETE FROM client_replica_cursors WHERE host_id = ?1 AND agent_id = ?2",
            params![resolved, agent_id],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn clear_replica_contiguous_seq_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        conn.execute(
            "DELETE FROM client_replica_cursors WHERE host_id = ?1 AND agent_id = ?2",
            params![host_id, agent_id],
        )?;
        Ok(())
    }

    /// Monotonically advance `contiguous_seq` for `agent_id`.
    /// When `require_event_present` is true, verifies that `(agent_id, seq)` was actually persisted
    /// into `client_replica_events`; if missing (e.g., an earlier replica write failed due to lock
    /// contention), clears the cursor so the next open heals via a full backfill and returns `Ok(false)`.
    pub fn advance_replica_contiguous_seq(
        &self,
        agent_id: &str,
        seq: u64,
        require_event_present: bool,
    ) -> Result<bool, StoreError> {
        if seq == 0 {
            return Ok(false);
        }
        let seq_i64 = i64::try_from(seq)
            .map_err(|_| StoreError::InvalidArgument("contiguous_seq exceeds i64".into()))?;
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let resolved = Self::resolve_legacy_replica_host_id(&tx, agent_id)?;
        let ok = Self::advance_replica_contiguous_seq_in_tx(
            &tx,
            &resolved,
            agent_id,
            seq_i64,
            require_event_present,
        )?;
        tx.commit()?;
        Ok(ok)
    }

    /// Host-scoped variant of [`OrbitStore::advance_replica_contiguous_seq`].
    pub fn advance_replica_contiguous_seq_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        seq: u64,
        require_event_present: bool,
    ) -> Result<bool, StoreError> {
        if seq == 0 {
            return Ok(false);
        }
        let seq_i64 = i64::try_from(seq)
            .map_err(|_| StoreError::InvalidArgument("contiguous_seq exceeds i64".into()))?;
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let ok = Self::advance_replica_contiguous_seq_in_tx(
            &tx,
            host_id,
            agent_id,
            seq_i64,
            require_event_present,
        )?;
        tx.commit()?;
        Ok(ok)
    }

    fn advance_replica_contiguous_seq_in_tx(
        tx: &rusqlite::Transaction<'_>,
        host_id: &str,
        agent_id: &str,
        seq_i64: i64,
        require_event_present: bool,
    ) -> Result<bool, StoreError> {
        if require_event_present {
            let exists: Option<i64> = tx
                .query_row(
                    "SELECT 1 FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2 AND seq = ?3 LIMIT 1",
                    params![host_id, agent_id, seq_i64],
                    |r| r.get(0),
                )
                .optional()?;
            if exists.is_none() {
                tx.execute(
                    "DELETE FROM client_replica_cursors WHERE host_id = ?1 AND agent_id = ?2",
                    params![host_id, agent_id],
                )?;
                return Ok(false);
            }
        }
        tx.execute(
            "INSERT INTO client_replica_cursors (host_id, agent_id, contiguous_seq)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                 contiguous_seq = MAX(client_replica_cursors.contiguous_seq, excluded.contiguous_seq)",
            params![host_id, agent_id, seq_i64],
        )?;
        Ok(true)
    }

    /// Replace all cached replica events for an agent after an authoritative server-side rewind.
    pub fn replace_replica_timeline(
        &self,
        agent_id: &str,
        events: &[TimelineEvent],
    ) -> Result<(), StoreError> {
        self.replace_replica_timeline_for_host("", agent_id, events)
    }

    /// Host-aware variant of `replace_replica_timeline` that keeps `client_timeline_fts` and
    /// `client_replica_cursors.contiguous_seq` cleanly reconciled for `(host_id, agent_id)`.
    pub fn replace_replica_timeline_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        events: &[TimelineEvent],
    ) -> Result<(), StoreError> {
        self.replace_replica_timeline_with_cursor_for_host(host_id, agent_id, events, None, None)
    }

    /// Replace replica events, search entries, and cursor metadata in one transaction.
    /// The cursor defaults to the last replaced sequence and the history flag defaults to false.
    pub fn replace_replica_timeline_with_cursor_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        events: &[TimelineEvent],
        contiguous_seq: Option<u64>,
        has_older: Option<bool>,
    ) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let resolved_host = search::resolve_replica_host_id(&tx, host_id, agent_id);
        let old_rowids: Vec<i64> = {
            let mut sel = tx.prepare_cached(
                "SELECT rowid FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2",
            )?;
            let rows = sel.query_map(params![resolved_host, agent_id], |r| r.get::<_, i64>(0))?;
            rows.collect::<Result<Vec<_>, _>>()?
        };
        search::delete_replica_fts_by_rowids(&tx, &old_rowids)?;
        tx.execute(
            "DELETE FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2",
            params![resolved_host, agent_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_cursors WHERE host_id = ?1 AND agent_id = ?2",
            params![resolved_host, agent_id],
        )?;
        let mut max_seq: u64 = 0;
        for ev in events {
            let seq_i64 = i64::try_from(ev.seq)
                .map_err(|_| StoreError::InvalidArgument("sequence number exceeds i64".into()))?;
            let payload_json = serde_json::to_string(&ev.payload)?;
            let ts_str = ev.timestamp.to_rfc3339();
            let event_type = payload_event_type(&ev.payload);
            let ckey = coalesce_key(&ev.payload);
            {
                let mut ins_stmt = tx.prepare_cached(
                    "INSERT INTO client_replica_events (host_id, agent_id, seq, epoch, turn_id, timestamp, payload_json, event_type, coalesce_key)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                )?;
                ins_stmt.execute(params![
                    &resolved_host,
                    agent_id,
                    seq_i64,
                    ev.epoch,
                    ev.turn_id,
                    ts_str,
                    payload_json,
                    event_type,
                    ckey.as_deref()
                ])?;
            }
            let rowid = tx.last_insert_rowid();
            search::sync_replica_fts_insert(&tx, rowid, &resolved_host, agent_id, &ev.payload)?;
            if ev.seq > max_seq {
                max_seq = ev.seq;
            }
        }
        if max_seq > 0 || contiguous_seq.is_some() || has_older.is_some() {
            let cursor = i64::try_from(contiguous_seq.unwrap_or(max_seq))
                .map_err(|_| StoreError::InvalidArgument("contiguous_seq exceeds i64".into()))?;
            tx.execute(
                "INSERT INTO client_replica_cursors (host_id, agent_id, contiguous_seq, has_older)
                 VALUES (?1, ?2, ?3, ?4)",
                params![resolved_host, agent_id, cursor, has_older.unwrap_or(false)],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn fetch_replica_timeline(
        &self,
        agent_id: &str,
        limit: usize,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE agent_id = ?1
             ORDER BY seq ASC
             LIMIT ?2",
        )?;
        let (events, _) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id, limit as i64],
            limit,
            usize::MAX,
        )?;
        Ok(events)
    }

    pub fn fetch_replica_timeline_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        limit: usize,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE host_id = ?1 AND agent_id = ?2
             ORDER BY seq ASC
             LIMIT ?3",
        )?;
        let (events, _) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![host_id, agent_id, limit as i64],
            limit,
            usize::MAX,
        )?;
        Ok(events)
    }

    /// Fetch the newest `limit` events from the local client replica in ascending `seq` order,
    /// along with `has_older` indicating whether earlier history exists in `client_replica_events`.
    pub fn fetch_replica_timeline_tail(
        &self,
        agent_id: &str,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        let limit = limit.max(1);
        let conn = self.read_conn()?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE agent_id = ?1
             ORDER BY seq DESC
             LIMIT ?2",
        )?;
        let (mut events, has_older) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id, fetch_limit],
            limit,
            usize::MAX,
        )?;
        events.reverse();
        Ok((events, has_older))
    }

    /// Host-scoped variant of [`OrbitStore::fetch_replica_timeline_tail`].
    pub fn fetch_replica_timeline_tail_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        let limit = limit.max(1);
        let conn = self.read_conn()?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE host_id = ?1 AND agent_id = ?2
             ORDER BY seq DESC
             LIMIT ?3",
        )?;
        let (mut events, has_older) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![host_id, agent_id, fetch_limit],
            limit,
            usize::MAX,
        )?;
        events.reverse();
        Ok((events, has_older))
    }

    /// Fetch up to `limit` events strictly older than `before_seq` from the local client replica
    /// in ascending `seq` order, returning `(events, has_more_older)`.
    pub fn fetch_replica_timeline_before(
        &self,
        agent_id: &str,
        before_seq: u64,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        if before_seq <= 1 {
            return Ok((Vec::new(), false));
        }
        let limit = limit.max(1);
        let before_i64 = i64::try_from(before_seq)
            .map_err(|_| StoreError::InvalidArgument("before_seq exceeds i64".into()))?;
        let conn = self.read_conn()?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE agent_id = ?1 AND seq < ?2
             ORDER BY seq DESC
             LIMIT ?3",
        )?;
        let (mut events, has_more_older) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id, before_i64, fetch_limit],
            limit,
            usize::MAX,
        )?;
        events.reverse();
        Ok((events, has_more_older))
    }

    /// Host-scoped variant of [`OrbitStore::fetch_replica_timeline_before`].
    pub fn fetch_replica_timeline_before_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        before_seq: u64,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), StoreError> {
        if before_seq <= 1 {
            return Ok((Vec::new(), false));
        }
        let limit = limit.max(1);
        let before_i64 = i64::try_from(before_seq)
            .map_err(|_| StoreError::InvalidArgument("before_seq exceeds i64".into()))?;
        let conn = self.read_conn()?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE host_id = ?1 AND agent_id = ?2 AND seq < ?3
             ORDER BY seq DESC
             LIMIT ?4",
        )?;
        let (mut events, has_more_older) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![host_id, agent_id, before_i64, fetch_limit],
            limit,
            usize::MAX,
        )?;
        events.reverse();
        Ok((events, has_more_older))
    }

    pub fn has_replica_timeline_before(
        &self,
        agent_id: &str,
        before_seq: u64,
    ) -> Result<bool, StoreError> {
        if before_seq <= 1 {
            return Ok(false);
        }
        let before_i64 = i64::try_from(before_seq)
            .map_err(|_| StoreError::InvalidArgument("before_seq exceeds i64".into()))?;
        let conn = self.read_conn()?;
        let found: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM client_replica_events WHERE agent_id = ?1 AND seq < ?2 LIMIT 1",
                params![agent_id, before_i64],
                |row| row.get(0),
            )
            .optional()?;
        Ok(found.is_some())
    }

    pub fn has_replica_timeline_before_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        before_seq: u64,
    ) -> Result<bool, StoreError> {
        if before_seq <= 1 {
            return Ok(false);
        }
        let before_i64 = i64::try_from(before_seq)
            .map_err(|_| StoreError::InvalidArgument("before_seq exceeds i64".into()))?;
        let conn = self.read_conn()?;
        let found: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2 AND seq < ?3 LIMIT 1",
                params![host_id, agent_id, before_i64],
                |row| row.get(0),
            )
            .optional()?;
        Ok(found.is_some())
    }

    /// Fetch the entire locally replicated timeline for an agent without an artificial row cap
    /// (used for full-fidelity conversation export and code-block extraction).
    pub fn fetch_replica_timeline_all(
        &self,
        agent_id: &str,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE agent_id = ?1
             ORDER BY seq ASC",
        )?;
        let (events, _) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![agent_id],
            usize::MAX,
            usize::MAX,
        )?;
        Ok(events)
    }

    /// Host-scoped variant of [`OrbitStore::fetch_replica_timeline_all`].
    pub fn fetch_replica_timeline_all_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT seq, epoch, agent_id, turn_id, timestamp, payload_json
             FROM client_replica_events
             WHERE host_id = ?1 AND agent_id = ?2
             ORDER BY seq ASC",
        )?;
        let (events, _) = Self::collect_timeline_rows_budgeted(
            &mut stmt,
            params![host_id, agent_id],
            usize::MAX,
            usize::MAX,
        )?;
        Ok(events)
    }

    fn resolve_replica_outline_session(
        conn: &rusqlite::Connection,
        host_id: Option<&str>,
        agent_id: &str,
    ) -> Result<(orbit_protocol::AgentMessageSessionKind, Option<String>), StoreError> {
        let raw_json: Option<String> = match host_id {
            Some(hid) => conn
                .query_row(
                    "SELECT payload_json FROM client_replica_agents WHERE host_id = ?1 AND agent_id = ?2",
                    params![hid, agent_id],
                    |r| r.get(0),
                )
                .optional()?,
            None => conn
                .query_row(
                    "SELECT payload_json FROM client_replica_agents WHERE agent_id = ?1 LIMIT 1",
                    params![agent_id],
                    |r| r.get(0),
                )
                .optional()?,
        };
        let Some(ag) = raw_json
            .as_deref()
            .and_then(|raw| serde_json::from_str::<AgentSummary>(raw).ok())
        else {
            return Ok((
                orbit_protocol::AgentMessageSessionKind::PrimaryConversation,
                None,
            ));
        };
        let session_kind =
            orbit_protocol::AgentMessageSessionKind::from_session_tier(ag.session_tier());
        let routed_by = ag.routed_by_agent_id().map(ToOwned::to_owned);
        Ok((session_kind, routed_by))
    }

    /// Read user-prompt and visible direct-agent-dispatch anchors from the local client replica
    /// in chronological order so tail-hydrated stages retain pre-tail outline anchors.
    pub fn fetch_replica_outline_prompts(
        &self,
        agent_id: &str,
    ) -> Result<Vec<TimelineOutlinePrompt>, StoreError> {
        let conn = self.read_conn()?;
        let (session_kind, routed_by_agent_id) =
            Self::resolve_replica_outline_session(&conn, None, agent_id)?;
        let mut stmt = conn.prepare_cached(
            "SELECT seq, payload_json FROM client_replica_events
             WHERE agent_id = ?1 AND event_type = 'user_prompt'
             UNION ALL
             SELECT seq, payload_json FROM client_replica_events
             WHERE agent_id = ?1 AND event_type = 'agent_message'
             ORDER BY seq ASC",
        )?;
        Self::collect_outline_prompts(
            &mut stmt,
            params![agent_id],
            session_kind,
            routed_by_agent_id.as_deref(),
        )
    }

    /// Host-scoped variant of [`OrbitStore::fetch_replica_outline_prompts`].
    pub fn fetch_replica_outline_prompts_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<Vec<TimelineOutlinePrompt>, StoreError> {
        let conn = self.read_conn()?;
        let (session_kind, routed_by_agent_id) =
            Self::resolve_replica_outline_session(&conn, Some(host_id), agent_id)?;
        let mut stmt = conn.prepare_cached(
            "SELECT seq, payload_json FROM client_replica_events
             WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'user_prompt'
             UNION ALL
             SELECT seq, payload_json FROM client_replica_events
             WHERE host_id = ?1 AND agent_id = ?2 AND event_type = 'agent_message'
             ORDER BY seq ASC",
        )?;
        Self::collect_outline_prompts(
            &mut stmt,
            params![host_id, agent_id],
            session_kind,
            routed_by_agent_id.as_deref(),
        )
    }

    pub fn upsert_replica_workspaces(
        &self,
        host_id: &str,
        workspaces: &[WorkspaceSummary],
    ) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute(
            "DELETE FROM client_replica_workspaces WHERE host_id = ?1",
            params![host_id],
        )?;
        {
            let mut ins_stmt = tx.prepare_cached(
                "INSERT INTO client_replica_workspaces (host_id, workspace_id, payload_json)
                 VALUES (?1, ?2, ?3)",
            )?;
            for ws in workspaces {
                let json = serde_json::to_string(ws)?;
                ins_stmt.execute(params![host_id, ws.workspace_id, json])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub fn upsert_single_replica_workspace(
        &self,
        host_id: &str,
        ws: &WorkspaceSummary,
    ) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        let json = serde_json::to_string(ws)?;
        conn.execute(
            "INSERT INTO client_replica_workspaces (host_id, workspace_id, payload_json)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(host_id, workspace_id) DO UPDATE SET payload_json = excluded.payload_json",
            params![host_id, ws.workspace_id, json],
        )?;
        Ok(())
    }

    pub fn list_replica_workspaces(
        &self,
        host_id: &str,
    ) -> Result<Vec<WorkspaceSummary>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt =
            conn.prepare("SELECT payload_json FROM client_replica_workspaces WHERE host_id = ?1")?;
        let rows = stmt.query_map(params![host_id], |r| r.get::<_, String>(0))?;
        let mut out = Vec::new();
        for r in rows {
            if let Ok(ws) = serde_json::from_str::<WorkspaceSummary>(&r?) {
                out.push(ws);
            }
        }
        Ok(out)
    }

    pub fn upsert_replica_agents(
        &self,
        host_id: &str,
        agents: &[AgentSummary],
    ) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut existing_ids: Vec<String> = Vec::new();
        let mut existing_human_prompt_by_agent: HashMap<String, DateTime<Utc>> = HashMap::new();
        {
            let mut stmt = tx.prepare_cached(
                "SELECT agent_id,
                        COALESCE(last_human_prompt_at, json_extract(payload_json, '$.last_human_prompt_at'))
                 FROM client_replica_agents
                 WHERE host_id = ?1",
            )?;
            let rows = stmt.query_map(params![host_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Option<String>>(1).unwrap_or(None),
                ))
            })?;
            for row in rows {
                let (agent_id, ts_str) = row?;
                if let Some(prev_ts) = ts_str.as_deref().and_then(parse_ts_opt) {
                    existing_human_prompt_by_agent.insert(agent_id.clone(), prev_ts);
                }
                existing_ids.push(agent_id);
            }
        }
        let incoming_ids: HashSet<&str> = agents.iter().map(|a| a.agent_id.as_str()).collect();
        for old_id in &existing_ids {
            if !incoming_ids.contains(old_id.as_str()) {
                search::delete_replica_fts_for_host_agent(&tx, host_id, old_id)?;
                {
                    let mut del_ev = tx.prepare_cached(
                        "DELETE FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2",
                    )?;
                    del_ev.execute(params![host_id, old_id])?;
                }
                {
                    let mut del_cur = tx.prepare_cached(
                        "DELETE FROM client_replica_cursors WHERE host_id = ?1 AND agent_id = ?2",
                    )?;
                    del_cur.execute(params![host_id, old_id])?;
                }
            }
        }
        tx.execute(
            "DELETE FROM client_replica_agents WHERE host_id = ?1",
            params![host_id],
        )?;
        {
            let mut ins_stmt = tx.prepare_cached(
                "INSERT INTO client_replica_agents (
                    host_id, agent_id, payload_json, forked_from_agent_id, forked_at_seq,
                    fast_mode, acp_agent_id, last_human_prompt_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            )?;
            for ag in agents {
                let mut merged = ag.clone();
                let prev_ts = existing_human_prompt_by_agent.get(&ag.agent_id).copied();
                merged.last_human_prompt_at = max_opt_utc(prev_ts, ag.last_human_prompt_at);
                let json = serde_json::to_string(&merged)?;
                let forked_at_i64 = merged.forked_at_seq.and_then(|s| i64::try_from(s).ok());
                ins_stmt.execute(params![
                    host_id,
                    merged.agent_id,
                    json,
                    merged.forked_from_agent_id,
                    forked_at_i64,
                    i32::from(merged.fast_mode),
                    merged.acp_agent_id,
                    merged.last_human_prompt_at.map(|t| t.to_rfc3339()),
                ])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub fn upsert_single_replica_agent(
        &self,
        host_id: &str,
        ag: &AgentSummary,
    ) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let existing_human_prompt_at = tx
            .prepare_cached(
                "SELECT COALESCE(last_human_prompt_at, json_extract(payload_json, '$.last_human_prompt_at'))
                 FROM client_replica_agents
                 WHERE host_id = ?1 AND agent_id = ?2",
            )?
            .query_row(params![host_id, ag.agent_id], |r| {
                r.get::<_, Option<String>>(0)
            })
            .optional()?
            .flatten()
            .as_deref()
            .and_then(parse_ts_opt);
        let mut merged = ag.clone();
        merged.last_human_prompt_at =
            max_opt_utc(existing_human_prompt_at, ag.last_human_prompt_at);
        let json = serde_json::to_string(&merged)?;
        let forked_at_i64 = merged.forked_at_seq.and_then(|s| i64::try_from(s).ok());
        tx.prepare_cached(
            "INSERT INTO client_replica_agents (
                host_id, agent_id, payload_json, forked_from_agent_id, forked_at_seq,
                fast_mode, acp_agent_id, last_human_prompt_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                payload_json = excluded.payload_json,
                forked_from_agent_id = excluded.forked_from_agent_id,
                forked_at_seq = excluded.forked_at_seq,
                fast_mode = excluded.fast_mode,
                acp_agent_id = excluded.acp_agent_id,
                last_human_prompt_at = excluded.last_human_prompt_at",
        )?
        .execute(params![
            host_id,
            merged.agent_id,
            json,
            merged.forked_from_agent_id,
            forked_at_i64,
            i32::from(merged.fast_mode),
            merged.acp_agent_id,
            merged.last_human_prompt_at.map(|t| t.to_rfc3339()),
        ])?;
        tx.commit()?;
        Ok(())
    }

    pub fn delete_replica_agent(&self, host_id: &str, agent_id: &str) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        search::delete_replica_fts_for_host_agent(&tx, host_id, agent_id)?;
        tx.execute(
            "DELETE FROM client_replica_events WHERE host_id = ?1 AND agent_id = ?2",
            params![host_id, agent_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_cursors WHERE host_id = ?1 AND agent_id = ?2",
            params![host_id, agent_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_agents WHERE host_id = ?1 AND agent_id = ?2",
            params![host_id, agent_id],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn list_replica_agents(&self, host_id: &str) -> Result<Vec<AgentSummary>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT payload_json, fast_mode, acp_agent_id, last_human_prompt_at
             FROM client_replica_agents
             WHERE host_id = ?1",
        )?;
        let rows = stmt.query_map(params![host_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, Option<i32>>(1)?.map(|v| v != 0),
                r.get::<_, Option<String>>(2).unwrap_or(None),
                r.get::<_, Option<String>>(3).unwrap_or(None),
            ))
        })?;
        let mut out = Vec::new();
        for r in rows {
            let (raw_json, fast_col_opt, col_acp_id, col_human_prompt_str) = r?;
            if let Ok(mut ag) = serde_json::from_str::<AgentSummary>(&raw_json) {
                if let Some(fast_col) = fast_col_opt {
                    ag.fast_mode = fast_col;
                }
                if ag.acp_agent_id.is_none() {
                    ag.acp_agent_id = col_acp_id;
                }
                let col_ts = col_human_prompt_str.as_deref().and_then(parse_ts_opt);
                ag.last_human_prompt_at = max_opt_utc(ag.last_human_prompt_at, col_ts);
                out.push(ag);
            }
        }
        Ok(out)
    }
    pub fn upsert_client_host(&self, host: &StoredHostProfile) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let endpoints_json = serde_json::to_string(&host.direct_endpoints)?;
        let meta_json = serde_json::to_string(&host.meta)?;
        conn.execute(
            "INSERT INTO client_hosts (
                host_id, display_name, daemon_pubkey_b64, direct_endpoints_json, relay_url, pairing_secret, mesh_participate, meta_json, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
             ON CONFLICT(host_id) DO UPDATE SET
                display_name = excluded.display_name,
                daemon_pubkey_b64 = excluded.daemon_pubkey_b64,
                direct_endpoints_json = excluded.direct_endpoints_json,
                relay_url = excluded.relay_url,
                pairing_secret = excluded.pairing_secret,
                mesh_participate = excluded.mesh_participate,
                meta_json = excluded.meta_json,
                updated_at = excluded.updated_at",
            params![
                host.host_id,
                host.display_name,
                host.daemon_pubkey_b64,
                endpoints_json,
                host.relay_url,
                self.secrets.seal(&format!("pairing_secret/{}", host.host_id), &host.pairing_secret)?,
                i32::from(host.mesh_participate),
                meta_json,
                Utc::now().to_rfc3339(),
            ],
        )?;
        Ok(())
    }
    pub fn list_client_hosts(&self) -> Result<Vec<StoredHostProfile>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT host_id, display_name, daemon_pubkey_b64, direct_endpoints_json, relay_url, meta_json, pairing_secret, mesh_participate
             FROM client_hosts ORDER BY updated_at DESC",
        )?;
        let rows = stmt.query_map([], |row| {
            let endpoints_str: String = row.get(3)?;
            let meta_opt: Option<String> = row.get(5)?;
            let direct_endpoints: Vec<String> =
                serde_json::from_str(&endpoints_str).unwrap_or_default();
            let meta: StoredHostMeta = meta_opt
                .as_deref()
                .and_then(|s| serde_json::from_str(s).ok())
                .unwrap_or_default();
            let mesh_participate = row.get::<_, i32>(7).unwrap_or(1) != 0;
            Ok(StoredHostProfile {
                host_id: row.get(0)?,
                display_name: row.get(1)?,
                daemon_pubkey_b64: row.get(2)?,
                direct_endpoints,
                relay_url: row.get(4)?,
                pairing_secret: row.get(6)?,
                mesh_participate,
                meta,
            })
        })?;
        rows.map(|row| {
            let mut host = row?;
            host.pairing_secret = self.secrets.open(
                &format!("pairing_secret/{}", host.host_id),
                &host.pairing_secret,
            )?;
            Ok(host)
        })
        .collect()
    }
    pub fn delete_client_host(&self, host_id: &str) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute(
            "DELETE FROM client_pending_outbox WHERE host_id=?1",
            [host_id],
        )?;
        search::delete_replica_fts_and_events_for_host(&tx, host_id)?;
        tx.execute(
            "DELETE FROM client_hosts WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_projects WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_workspaces WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_agents WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_thread_prefs WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.commit()?;
        Ok(())
    }
    pub fn clear_host_replica(&self, host_id: &str) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        search::delete_replica_fts_and_events_for_host(&tx, host_id)?;
        tx.execute(
            "DELETE FROM client_replica_workspaces WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_replica_agents WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.execute(
            "DELETE FROM client_thread_prefs WHERE host_id = ?1",
            params![host_id],
        )?;
        tx.commit()?;
        Ok(())
    }
    pub fn upsert_client_project(&self, proj: &StoredClientProject) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let dirs_json = serde_json::to_string(&proj.directories)?;
        conn.execute(
            "INSERT INTO client_projects (project_id, host_id, name, directories_json, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(project_id) DO UPDATE SET
                host_id = excluded.host_id,
                name = excluded.name,
                directories_json = excluded.directories_json,
                updated_at_ms = excluded.updated_at_ms",
            params![
                proj.project_id,
                proj.host_id,
                proj.name,
                dirs_json,
                proj.updated_at_ms
            ],
        )?;
        Ok(())
    }
    pub fn list_client_projects(&self) -> Result<Vec<StoredClientProject>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT project_id, host_id, name, directories_json, updated_at_ms
             FROM client_projects ORDER BY updated_at_ms DESC",
        )?;
        let rows = stmt.query_map([], |row| {
            let dirs_str: String = row.get(3)?;
            let directories: Vec<String> = serde_json::from_str(&dirs_str).unwrap_or_default();
            Ok(StoredClientProject {
                project_id: row.get(0)?,
                host_id: row.get(1)?,
                name: row.get(2)?,
                directories,
                updated_at_ms: row.get(4)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }
    pub fn delete_client_project(&self, project_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM client_projects WHERE project_id = ?1",
            params![project_id],
        )?;
        Ok(())
    }
    pub fn list_client_thread_prefs(&self) -> Result<Vec<ClientThreadPref>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             FROM client_thread_prefs
             ORDER BY pinned_order DESC, updated_at_ms DESC",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok(ClientThreadPref {
                host_id: row.get(0)?,
                agent_id: row.get(1)?,
                seen_seq: row.get::<_, i64>(2)?.max(0) as u64,
                is_pinned: row.get::<_, i64>(3)? != 0,
                pinned_order: row.get(4)?,
                updated_at_ms: row.get(5)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }
    pub fn upsert_client_thread_pref(&self, pref: &ClientThreadPref) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO client_thread_prefs (
                host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                seen_seq = excluded.seen_seq,
                is_pinned = excluded.is_pinned,
                pinned_order = excluded.pinned_order,
                updated_at_ms = excluded.updated_at_ms",
            params![
                pref.host_id,
                pref.agent_id,
                pref.seen_seq as i64,
                i32::from(pref.is_pinned),
                pref.pinned_order,
                pref.updated_at_ms,
            ],
        )?;
        Ok(())
    }
    pub fn set_client_thread_seen_seq(
        &self,
        host_id: &str,
        agent_id: &str,
        seen_seq: u64,
        force_reset: bool,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let sql = if force_reset {
            "INSERT INTO client_thread_prefs (
                host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             ) VALUES (?1, ?2, ?3, 0, 0, ?4)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                seen_seq = excluded.seen_seq,
                updated_at_ms = excluded.updated_at_ms"
        } else {
            "INSERT INTO client_thread_prefs (
                host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             ) VALUES (?1, ?2, ?3, 0, 0, ?4)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                seen_seq = MAX(client_thread_prefs.seen_seq, excluded.seen_seq),
                updated_at_ms = MAX(client_thread_prefs.updated_at_ms, excluded.updated_at_ms)"
        };
        conn.execute(sql, params![host_id, agent_id, seen_seq as i64, now_ms])?;
        Ok(())
    }
    pub fn set_client_thread_pinned(
        &self,
        host_id: &str,
        agent_id: &str,
        is_pinned: bool,
        pinned_order: i64,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO client_thread_prefs (
                host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             ) VALUES (?1, ?2, 0, ?3, ?4, ?5)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                is_pinned = excluded.is_pinned,
                pinned_order = excluded.pinned_order,
                updated_at_ms = excluded.updated_at_ms",
            params![
                host_id,
                agent_id,
                i32::from(is_pinned),
                pinned_order,
                now_ms,
            ],
        )?;
        Ok(())
    }
    pub fn migrate_client_thread_pref(
        &self,
        host_id: &str,
        old_agent_id: &str,
        new_agent_id: &str,
    ) -> Result<(), StoreError> {
        if old_agent_id == new_agent_id {
            return Ok(());
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        let read_pref = |tx: &rusqlite::Transaction<'_>,
                         aid: &str|
         -> Result<Option<ClientThreadPref>, StoreError> {
            tx.query_row(
                "SELECT host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
                 FROM client_thread_prefs
                 WHERE host_id = ?1 AND agent_id = ?2",
                params![host_id, aid],
                |row| {
                    Ok(ClientThreadPref {
                        host_id: row.get(0)?,
                        agent_id: row.get(1)?,
                        seen_seq: row.get::<_, i64>(2)?.max(0) as u64,
                        is_pinned: row.get::<_, i64>(3)? != 0,
                        pinned_order: row.get(4)?,
                        updated_at_ms: row.get(5)?,
                    })
                },
            )
            .optional()
            .map_err(Into::into)
        };

        let Some(old_pref) = read_pref(&tx, old_agent_id)? else {
            return Ok(());
        };
        let new_pref = read_pref(&tx, new_agent_id)?;
        let merged = match new_pref {
            Some(existing) => ClientThreadPref {
                host_id: host_id.to_string(),
                agent_id: new_agent_id.to_string(),
                seen_seq: existing.seen_seq.max(old_pref.seen_seq),
                is_pinned: existing.is_pinned || old_pref.is_pinned,
                pinned_order: match (existing.is_pinned, old_pref.is_pinned) {
                    (true, true) => existing.pinned_order.max(old_pref.pinned_order),
                    (true, false) => existing.pinned_order,
                    (false, true) => old_pref.pinned_order,
                    (false, false) => 0,
                },
                updated_at_ms: existing.updated_at_ms.max(old_pref.updated_at_ms),
            },
            None => ClientThreadPref {
                host_id: host_id.to_string(),
                agent_id: new_agent_id.to_string(),
                seen_seq: old_pref.seen_seq,
                is_pinned: old_pref.is_pinned,
                pinned_order: old_pref.pinned_order,
                updated_at_ms: old_pref.updated_at_ms,
            },
        };

        tx.execute(
            "INSERT INTO client_thread_prefs (
                host_id, agent_id, seen_seq, is_pinned, pinned_order, updated_at_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(host_id, agent_id) DO UPDATE SET
                seen_seq = excluded.seen_seq,
                is_pinned = excluded.is_pinned,
                pinned_order = excluded.pinned_order,
                updated_at_ms = excluded.updated_at_ms",
            params![
                merged.host_id,
                merged.agent_id,
                merged.seen_seq as i64,
                i32::from(merged.is_pinned),
                merged.pinned_order,
                merged.updated_at_ms,
            ],
        )?;
        tx.execute(
            "DELETE FROM client_thread_prefs WHERE host_id = ?1 AND agent_id = ?2",
            params![host_id, old_agent_id],
        )?;
        tx.commit()?;
        Ok(())
    }
    pub fn delete_client_thread_pref(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM client_thread_prefs WHERE host_id = ?1 AND agent_id = ?2",
            params![host_id, agent_id],
        )?;
        Ok(())
    }
    pub fn delete_client_thread_prefs_for_host(&self, host_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM client_thread_prefs WHERE host_id = ?1",
            params![host_id],
        )?;
        Ok(())
    }
    /// Purge legacy daemon-schema `timeline_events` / `turn_checkpoints` rows that accumulated in
    /// older client replica databases (`desktop-client.sqlite`) before `client_replica_events` was
    /// introduced. Only call this on client-side replica DBs — never on the daemon's `orbit.db`.
    pub fn purge_legacy_client_timeline_events(&self) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let legacy_count: i64 = conn
            .query_row("SELECT COUNT(*) FROM timeline_events", [], |row| row.get(0))
            .unwrap_or(0);
        if legacy_count <= 0 {
            return Ok(0);
        }
        search::clear_daemon_fts(&conn)?;
        conn.execute("DELETE FROM turn_checkpoints", [])?;
        conn.execute("DELETE FROM timeline_events", [])?;
        let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        if legacy_count >= 100 {
            let _ = conn.execute_batch("VACUUM;");
        }
        Ok(legacy_count as usize)
    }
}
