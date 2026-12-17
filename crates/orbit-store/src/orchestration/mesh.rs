//! Peer registrations, deletion timestamps and scoped mesh tokens.

use std::collections::HashMap;

use chrono::{DateTime, Utc};
use orbit_protocol::{MeshTokenSummary, ProviderKind};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::{OrbitStore, StoreError, parse_ts};

#[cfg(test)]
mod tests;

/// Default logical Mesh identifier for legacy / single-mesh registrations.
pub const DEFAULT_MESH_ID: &str = "default";

fn default_mesh_id() -> String {
    DEFAULT_MESH_ID.to_string()
}

/// Persisted outbound Connected Host entry owned by a Daemon, scoped to `mesh_id`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredConnectedHost {
    pub registration_id: String,
    #[serde(default = "default_mesh_id")]
    pub mesh_id: String,
    pub host_id: Option<String>,
    pub label: String,
    pub daemon_pubkey_b64: String,
    pub direct_endpoints: Vec<String>,
    pub relay_url: Option<String>,
    #[serde(default)]
    pub pairing_secret: String,
    #[serde(default)]
    pub token_id: Option<String>,
    #[serde(default)]
    pub ssh_alias: Option<String>,
    #[serde(default)]
    pub remote_daemon_port: Option<u16>,
    #[serde(default)]
    pub cached_hostname: Option<String>,
    #[serde(default)]
    pub cached_providers: Vec<ProviderKind>,
    #[serde(default)]
    pub updated_at_ms: i64,
    pub enabled: bool,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

/// Persisted revocable, least-privilege Scoped Mesh Token issued by this Daemon.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredMeshToken {
    pub token_id: String,
    pub mesh_id: String,
    pub peer_host_id: String,
    pub label: String,
    pub secret: String,
    #[serde(default)]
    pub allowed_host_ids: Vec<String>,
    pub created_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revoked_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_used_at: Option<DateTime<Utc>>,
}

impl StoredMeshToken {
    pub fn to_summary(&self) -> MeshTokenSummary {
        MeshTokenSummary {
            token_id: self.token_id.clone(),
            mesh_id: self.mesh_id.clone(),
            peer_host_id: self.peer_host_id.clone(),
            label: self.label.clone(),
            allowed_host_ids: self.allowed_host_ids.clone(),
            created_at: self.created_at,
            expires_at: self.expires_at,
            revoked_at: self.revoked_at,
            last_used_at: self.last_used_at,
        }
    }

    pub fn is_active_at(&self, now: DateTime<Utc>) -> bool {
        self.revoked_at.is_none()
            && self.expires_at.is_none_or(|exp| exp > now)
            && !self.secret.trim().is_empty()
    }
}

const SELECT_CONNECTED_HOST: &str = "SELECT
     registration_id, host_id, label, daemon_pubkey_b64, direct_endpoints_json, relay_url,
     enabled, created_at, updated_at, pairing_secret, ssh_alias, remote_daemon_port,
     mesh_id, token_id, cached_hostname, cached_providers_json, updated_at_ms
     FROM connected_hosts";

const SELECT_MESH_TOKEN: &str = "SELECT
     token_id, mesh_id, peer_host_id, label, secret, allowed_host_ids_json, created_at,
     expires_at, revoked_at, last_used_at
     FROM mesh_tokens";

impl OrbitStore {
    // --- Daemon-to-Daemon Connected Hosts (Scoped by mesh_id) ---

    pub fn upsert_connected_host(&self, host: &StoredConnectedHost) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let endpoints_json = serde_json::to_string(&host.direct_endpoints)?;
        let providers_json = serde_json::to_string(&host.cached_providers)?;
        let mesh_id = if host.mesh_id.trim().is_empty() {
            DEFAULT_MESH_ID
        } else {
            host.mesh_id.trim()
        };
        conn.execute(
            "INSERT INTO connected_hosts (
                registration_id, mesh_id, host_id, label, daemon_pubkey_b64,
                direct_endpoints_json, relay_url, pairing_secret, token_id,
                ssh_alias, remote_daemon_port, cached_hostname, cached_providers_json,
                updated_at_ms, enabled, created_at, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)
             ON CONFLICT(registration_id) DO UPDATE SET
                mesh_id = excluded.mesh_id,
                host_id = COALESCE(excluded.host_id, connected_hosts.host_id),
                label = excluded.label,
                daemon_pubkey_b64 = excluded.daemon_pubkey_b64,
                direct_endpoints_json = excluded.direct_endpoints_json,
                relay_url = excluded.relay_url,
                pairing_secret = excluded.pairing_secret,
                token_id = excluded.token_id,
                ssh_alias = COALESCE(excluded.ssh_alias, connected_hosts.ssh_alias),
                remote_daemon_port = COALESCE(excluded.remote_daemon_port, connected_hosts.remote_daemon_port),
                cached_hostname = COALESCE(excluded.cached_hostname, connected_hosts.cached_hostname),
                cached_providers_json = CASE
                    WHEN excluded.cached_providers_json != '[]' THEN excluded.cached_providers_json
                    ELSE connected_hosts.cached_providers_json
                END,
                updated_at_ms = excluded.updated_at_ms,
                enabled = excluded.enabled,
                updated_at = excluded.updated_at",
            params![
                host.registration_id,
                mesh_id,
                host.host_id,
                host.label,
                host.daemon_pubkey_b64,
                endpoints_json,
                host.relay_url,
                host.pairing_secret,
                host.token_id,
                host.ssh_alias,
                host.remote_daemon_port.map(i64::from),
                host.cached_hostname,
                providers_json,
                host.updated_at_ms,
                i32::from(host.enabled),
                host.created_at.to_rfc3339(),
                host.updated_at.to_rfc3339(),
            ],
        )?;
        Ok(())
    }

    pub fn list_connected_hosts(&self) -> Result<Vec<StoredConnectedHost>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(&format!("{SELECT_CONNECTED_HOST} ORDER BY created_at ASC"))?;
        let rows = stmt.query_map([], map_connected_host_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn list_connected_hosts_for_mesh(
        &self,
        mesh_id: &str,
    ) -> Result<Vec<StoredConnectedHost>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(&format!(
            "{SELECT_CONNECTED_HOST} WHERE mesh_id = ?1 ORDER BY created_at ASC"
        ))?;
        let rows = stmt.query_map(params![mesh_id], map_connected_host_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn list_distinct_connected_host_meshes(&self) -> Result<Vec<String>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt =
            conn.prepare("SELECT DISTINCT mesh_id FROM connected_hosts ORDER BY mesh_id ASC")?;
        let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn list_distinct_enabled_connected_host_meshes(&self) -> Result<Vec<String>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT DISTINCT mesh_id FROM connected_hosts WHERE enabled = 1 ORDER BY mesh_id ASC",
        )?;
        let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn get_connected_host(
        &self,
        registration_id: &str,
    ) -> Result<Option<StoredConnectedHost>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            &format!("{SELECT_CONNECTED_HOST} WHERE registration_id = ?1"),
            params![registration_id],
            map_connected_host_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn get_connected_host_by_host_id(
        &self,
        host_id: &str,
    ) -> Result<Option<StoredConnectedHost>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            &format!("{SELECT_CONNECTED_HOST} WHERE host_id = ?1 LIMIT 1"),
            params![host_id],
            map_connected_host_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn get_connected_host_in_mesh(
        &self,
        mesh_id: &str,
        host_id: &str,
    ) -> Result<Option<StoredConnectedHost>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            &format!("{SELECT_CONNECTED_HOST} WHERE mesh_id = ?1 AND host_id = ?2 LIMIT 1"),
            params![mesh_id, host_id],
            map_connected_host_row,
        )
        .optional()
        .map_err(Into::into)
    }

    /// A late Welcome must never restore a deleted registration or undo a user edit.
    /// Keep the last known values if a peer omitted its hostname or providers.
    pub fn update_connected_host_cache(
        &self,
        registration_id: &str,
        host_id: &str,
        hostname: &str,
        providers: &[ProviderKind],
    ) -> Result<(), StoreError> {
        let providers_json = serde_json::to_string(providers)?;
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE connected_hosts
             SET cached_hostname = COALESCE(NULLIF(?1, ''), cached_hostname),
                 cached_providers_json = COALESCE(NULLIF(?2, '[]'), cached_providers_json)
             WHERE registration_id = ?3 AND host_id = ?4 AND enabled = 1",
            params![hostname, providers_json, registration_id, host_id],
        )?;
        Ok(())
    }

    pub fn pin_connected_host_id(
        &self,
        registration_id: &str,
        host_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE connected_hosts SET host_id = ?1, updated_at = ?2 WHERE registration_id = ?3",
            params![host_id, Utc::now().to_rfc3339(), registration_id],
        )?;
        Ok(())
    }

    pub fn delete_connected_host(&self, registration_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM connected_hosts WHERE registration_id = ?1",
            params![registration_id],
        )?;
        Ok(())
    }

    // --- Mesh LWW Tombstones ---

    pub fn upsert_mesh_tombstone(
        &self,
        mesh_id: &str,
        host_id: &str,
        deleted_at_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO mesh_tombstones (mesh_id, host_id, deleted_at_ms)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(mesh_id, host_id) DO UPDATE SET
                deleted_at_ms = MAX(mesh_tombstones.deleted_at_ms, excluded.deleted_at_ms)",
            params![mesh_id, host_id, deleted_at_ms],
        )?;
        Ok(())
    }

    pub fn get_mesh_tombstone(
        &self,
        mesh_id: &str,
        host_id: &str,
    ) -> Result<Option<i64>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT deleted_at_ms FROM mesh_tombstones WHERE mesh_id = ?1 AND host_id = ?2",
            params![mesh_id, host_id],
            |r| r.get(0),
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn clear_mesh_tombstone(&self, mesh_id: &str, host_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM mesh_tombstones WHERE mesh_id = ?1 AND host_id = ?2",
            params![mesh_id, host_id],
        )?;
        Ok(())
    }

    pub fn list_mesh_tombstones(&self, mesh_id: &str) -> Result<HashMap<String, i64>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt =
            conn.prepare("SELECT host_id, deleted_at_ms FROM mesh_tombstones WHERE mesh_id = ?1")?;
        let rows = stmt.query_map(params![mesh_id], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
        })?;
        rows.collect::<Result<HashMap<_, _>, _>>()
            .map_err(Into::into)
    }

    // --- Revocable Scoped Mesh Tokens ---

    pub fn upsert_mesh_token(&self, token: &StoredMeshToken) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let allowed_json = serde_json::to_string(&token.allowed_host_ids)?;
        conn.execute(
            "INSERT INTO mesh_tokens (
                token_id, mesh_id, peer_host_id, label, secret, allowed_host_ids_json,
                created_at, expires_at, revoked_at, last_used_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
             ON CONFLICT(token_id) DO UPDATE SET
                mesh_id = excluded.mesh_id,
                peer_host_id = excluded.peer_host_id,
                label = excluded.label,
                secret = excluded.secret,
                allowed_host_ids_json = excluded.allowed_host_ids_json,
                expires_at = excluded.expires_at,
                revoked_at = excluded.revoked_at,
                last_used_at = COALESCE(excluded.last_used_at, mesh_tokens.last_used_at)",
            params![
                token.token_id,
                token.mesh_id,
                token.peer_host_id,
                token.label,
                token.secret,
                allowed_json,
                token.created_at.to_rfc3339(),
                token.expires_at.map(|t| t.to_rfc3339()),
                token.revoked_at.map(|t| t.to_rfc3339()),
                token.last_used_at.map(|t| t.to_rfc3339()),
            ],
        )?;
        Ok(())
    }

    pub fn list_mesh_tokens(
        &self,
        mesh_id: Option<&str>,
    ) -> Result<Vec<StoredMeshToken>, StoreError> {
        let conn = self.read_conn()?;
        if let Some(mid) = mesh_id {
            let mut stmt = conn.prepare(&format!(
                "{SELECT_MESH_TOKEN} WHERE mesh_id = ?1 ORDER BY created_at DESC"
            ))?;
            let rows = stmt.query_map(params![mid], map_mesh_token_row)?;
            rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
        } else {
            let mut stmt =
                conn.prepare(&format!("{SELECT_MESH_TOKEN} ORDER BY created_at DESC"))?;
            let rows = stmt.query_map([], map_mesh_token_row)?;
            rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
        }
    }

    pub fn list_active_mesh_tokens(
        &self,
        now: DateTime<Utc>,
    ) -> Result<Vec<StoredMeshToken>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(&format!(
            "{SELECT_MESH_TOKEN} WHERE revoked_at IS NULL ORDER BY created_at DESC"
        ))?;
        let rows = stmt.query_map([], map_mesh_token_row)?;
        let mut out = Vec::new();
        for row in rows {
            let tok = row?;
            if tok.is_active_at(now) {
                out.push(tok);
            }
        }
        Ok(out)
    }

    pub fn find_active_mesh_token_by_secret(
        &self,
        secret: &str,
        now: DateTime<Utc>,
    ) -> Result<Option<StoredMeshToken>, StoreError> {
        let provided = secret.trim();
        if provided.is_empty() {
            return Ok(None);
        }
        let active = self.list_active_mesh_tokens(now)?;
        let mut matched: Option<StoredMeshToken> = None;
        for tok in active {
            if orbit_crypto::constant_time_eq(tok.secret.as_bytes(), provided.as_bytes())
                && matched.is_none()
            {
                matched = Some(tok);
            }
        }
        Ok(matched)
    }

    pub fn find_active_mesh_token_for_peer(
        &self,
        mesh_id: &str,
        peer_host_id: &str,
        now: DateTime<Utc>,
    ) -> Result<Option<StoredMeshToken>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(&format!(
            "{SELECT_MESH_TOKEN} WHERE revoked_at IS NULL AND mesh_id = ?1 AND peer_host_id = ?2 ORDER BY created_at DESC"
        ))?;
        let rows = stmt.query_map(params![mesh_id, peer_host_id], map_mesh_token_row)?;
        for row in rows {
            let tok = row?;
            if tok.is_active_at(now) {
                return Ok(Some(tok));
            }
        }
        Ok(None)
    }

    pub fn is_mesh_token_active(
        &self,
        token_id: &str,
        secret: &str,
        now: DateTime<Utc>,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let row: Option<StoredMeshToken> = conn
            .query_row(
                &format!("{SELECT_MESH_TOKEN} WHERE token_id = ?1"),
                params![token_id],
                map_mesh_token_row,
            )
            .optional()?;
        Ok(row.is_some_and(|tok| {
            tok.is_active_at(now)
                && orbit_crypto::constant_time_eq(tok.secret.as_bytes(), secret.as_bytes())
        }))
    }

    /// Verify that `token_id` is still active with matching `secret` AND that its persisted
    /// normalized `allowed_host_ids` set still equals `expected_allowed_hosts`. When a token's
    /// host allowlist expands in place, existing live peer sessions fail this check cleanly and
    /// immediately reconnect using the same valid secret to load the updated `MeshScope`.
    pub fn is_mesh_token_active_matching_scope(
        &self,
        token_id: &str,
        secret: &str,
        expected_allowed_hosts: &[String],
        now: DateTime<Utc>,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let row: Option<StoredMeshToken> = conn
            .query_row(
                &format!("{SELECT_MESH_TOKEN} WHERE token_id = ?1"),
                params![token_id],
                map_mesh_token_row,
            )
            .optional()?;
        Ok(row.is_some_and(|tok| {
            if !tok.is_active_at(now)
                || !orbit_crypto::constant_time_eq(tok.secret.as_bytes(), secret.as_bytes())
            {
                return false;
            }
            let persisted: std::collections::BTreeSet<&str> = tok
                .allowed_host_ids
                .iter()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .collect();
            let expected: std::collections::BTreeSet<&str> = expected_allowed_hosts
                .iter()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .collect();
            persisted == expected
        }))
    }

    /// Atomically migrate all agents and schedules bound to `from_mesh_id` onto `to_mesh_id`
    /// without altering `updated_at` timestamps or sidebar ordering. Preserves explicit
    /// `orbit.mesh_hosts` / `allowed_host_ids` narrowing when present.
    pub fn migrate_mesh_scope(
        &self,
        from_mesh_id: &str,
        to_mesh_id: &str,
    ) -> Result<
        (
            Vec<orbit_protocol::AgentSummary>,
            Vec<orbit_protocol::ScheduleSpec>,
        ),
        StoreError,
    > {
        let from_clean = from_mesh_id.trim();
        let to_clean = to_mesh_id.trim();
        if from_clean.is_empty() || to_clean.is_empty() || from_clean == to_clean {
            return Ok((Vec::new(), Vec::new()));
        }
        let mut migrated_agent_ids: Vec<String> = Vec::new();
        let mut migrated_schedule_ids: Vec<String> = Vec::new();
        {
            let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let agent_rows: Vec<(String, String)> = {
                let mut stmt = tx.prepare("SELECT agent_id, labels_json FROM agents")?;
                let rows =
                    stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            for (agent_id, raw_labels) in agent_rows {
                let Ok(mut labels) = serde_json::from_str::<HashMap<String, String>>(&raw_labels)
                else {
                    continue;
                };
                if labels.get(orbit_protocol::LABEL_MESH_ID).map(|v| v.trim()) == Some(from_clean) {
                    labels.insert(
                        orbit_protocol::LABEL_MESH_ID.to_string(),
                        to_clean.to_string(),
                    );
                    let next_json = serde_json::to_string(&labels)?;
                    tx.execute(
                        "UPDATE agents SET labels_json = ?1 WHERE agent_id = ?2",
                        params![next_json, agent_id],
                    )?;
                    migrated_agent_ids.push(agent_id);
                }
            }
            let sched_rows: Vec<(String, Option<String>)> = {
                let mut stmt = tx.prepare(
                    "SELECT schedule_id, mesh_scope_json FROM schedules WHERE mesh_scope_json IS NOT NULL",
                )?;
                let rows = stmt.query_map([], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?))
                })?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            for (schedule_id, raw_scope) in sched_rows {
                let Some(raw) = raw_scope else {
                    continue;
                };
                let Ok(mut scope) = serde_json::from_str::<orbit_protocol::MeshScope>(&raw) else {
                    continue;
                };
                if scope.mesh_id.trim() == from_clean {
                    scope.mesh_id = to_clean.to_string();
                    let next_json = serde_json::to_string(&scope)?;
                    tx.execute(
                        "UPDATE schedules SET mesh_scope_json = ?1 WHERE schedule_id = ?2",
                        params![next_json, schedule_id],
                    )?;
                    migrated_schedule_ids.push(schedule_id);
                }
            }
            tx.commit()?;
        }
        let mut migrated_agents = Vec::with_capacity(migrated_agent_ids.len());
        for aid in migrated_agent_ids {
            if let Some(ag) = self.get_agent(&aid)? {
                migrated_agents.push(ag);
            }
        }
        let mut migrated_schedules = Vec::with_capacity(migrated_schedule_ids.len());
        for sid in migrated_schedule_ids {
            if let Some(sc) = self.get_schedule(&sid)? {
                migrated_schedules.push(sc);
            }
        }
        Ok((migrated_agents, migrated_schedules))
    }

    pub fn touch_mesh_token_last_used(
        &self,
        token_id: &str,
        now: DateTime<Utc>,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE mesh_tokens SET last_used_at = ?1 WHERE token_id = ?2",
            params![now.to_rfc3339(), token_id],
        )?;
        Ok(())
    }

    pub fn revoke_mesh_tokens(
        &self,
        token_id: Option<&str>,
        mesh_id: Option<&str>,
        peer_host_id: Option<&str>,
        now: DateTime<Utc>,
    ) -> Result<usize, StoreError> {
        let clean_tid = token_id.map(str::trim).filter(|s| !s.is_empty());
        let clean_mid = mesh_id.map(str::trim).filter(|s| !s.is_empty());
        let clean_peer = peer_host_id.map(str::trim).filter(|s| !s.is_empty());
        if clean_tid.is_none() && clean_mid.is_none() && clean_peer.is_none() {
            return Err(StoreError::InvalidArgument(
                "revoke_mesh_tokens requires at least one of token_id, mesh_id, or peer_host_id"
                    .into(),
            ));
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut clauses: Vec<&'static str> = vec!["revoked_at IS NULL"];
        let mut values: Vec<String> = vec![now.to_rfc3339()];
        if let Some(tid) = clean_tid {
            clauses.push("token_id = ?");
            values.push(tid.to_string());
        }
        if let Some(mid) = clean_mid {
            clauses.push("mesh_id = ?");
            values.push(mid.to_string());
        }
        if let Some(pid) = clean_peer {
            clauses.push("peer_host_id = ?");
            values.push(pid.to_string());
        }
        let sql = format!(
            "UPDATE mesh_tokens SET revoked_at = ? WHERE {}",
            clauses.join(" AND ")
        );
        let affected = conn.execute(&sql, rusqlite::params_from_iter(values.iter()))?;
        Ok(affected)
    }

    pub fn revoke_all_mesh_tokens(&self, now: DateTime<Utc>) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let affected = conn.execute(
            "UPDATE mesh_tokens SET revoked_at = ?1 WHERE revoked_at IS NULL",
            params![now.to_rfc3339()],
        )?;
        Ok(affected)
    }

    pub fn prune_expired_mesh_tokens(&self, now: DateTime<Utc>) -> Result<usize, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let expired_ids: Vec<String> = {
            let mut stmt = tx.prepare(
                "SELECT token_id, expires_at FROM mesh_tokens WHERE expires_at IS NOT NULL",
            )?;
            let rows =
                stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
            let mut ids = Vec::new();
            for row in rows {
                let (tid, exp_s) = row?;
                if parse_ts(&exp_s) <= now {
                    ids.push(tid);
                }
            }
            ids
        };
        let mut removed = 0usize;
        for tid in expired_ids {
            removed += tx.execute("DELETE FROM mesh_tokens WHERE token_id = ?1", params![tid])?;
        }
        tx.commit()?;
        Ok(removed)
    }
}

fn map_connected_host_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<StoredConnectedHost> {
    let ep_s: String = row.get(4)?;
    let created_s: String = row.get(7)?;
    let updated_s: String = row.get(8)?;
    let remote_port_i: Option<i64> = row.get(11)?;
    let mesh_id: String = row.get(12)?;
    let providers_s: String = row.get(15)?;
    Ok(StoredConnectedHost {
        registration_id: row.get(0)?,
        mesh_id: if mesh_id.trim().is_empty() {
            DEFAULT_MESH_ID.to_string()
        } else {
            mesh_id
        },
        host_id: row.get(1)?,
        label: row.get(2)?,
        daemon_pubkey_b64: row.get(3)?,
        direct_endpoints: serde_json::from_str(&ep_s).unwrap_or_default(),
        relay_url: row.get(5)?,
        pairing_secret: row.get(9)?,
        token_id: row.get(13)?,
        ssh_alias: row.get(10)?,
        remote_daemon_port: remote_port_i.and_then(|p| u16::try_from(p).ok()),
        cached_hostname: row.get(14)?,
        cached_providers: serde_json::from_str(&providers_s).unwrap_or_default(),
        updated_at_ms: row.get(16)?,
        enabled: row.get::<_, i32>(6)? != 0,
        created_at: parse_ts(&created_s),
        updated_at: parse_ts(&updated_s),
    })
}

fn map_mesh_token_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<StoredMeshToken> {
    let allowed_s: String = row.get(5)?;
    let created_s: String = row.get(6)?;
    let expires_opt: Option<String> = row.get(7)?;
    let revoked_opt: Option<String> = row.get(8)?;
    let last_used_opt: Option<String> = row.get(9)?;
    Ok(StoredMeshToken {
        token_id: row.get(0)?,
        mesh_id: row.get(1)?,
        peer_host_id: row.get(2)?,
        label: row.get(3)?,
        secret: row.get(4)?,
        allowed_host_ids: serde_json::from_str(&allowed_s).unwrap_or_default(),
        created_at: parse_ts(&created_s),
        expires_at: expires_opt.as_deref().map(parse_ts),
        revoked_at: revoked_opt.as_deref().map(parse_ts),
        last_used_at: last_used_opt.as_deref().map(parse_ts),
    })
}
