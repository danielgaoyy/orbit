//! Peer registrations, deletion timestamps and scoped mesh tokens.

use std::cmp::Reverse;
use std::collections::{BTreeMap, HashMap, HashSet};

use chrono::{DateTime, Utc};
use orbit_protocol::{AgentStatus, AgentSummary, MeshTokenSummary, ProviderKind, ScheduleSpec};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::{OrbitStore, StoreError, parse_ts};

#[cfg(test)]
mod tests;

/// Default logical Mesh identifier for legacy / single-mesh registrations.
pub const DEFAULT_MESH_ID: &str = "default";

/// Returns `true` when `mesh_id` matches the auto-generated `fleet_<32 hex>` UUID format
/// minted by `OrbitAppCore::active_mesh_id()`.
pub fn is_auto_generated_fleet_mesh_id(mesh_id: &str) -> bool {
    let Some(suffix) = mesh_id.trim().strip_prefix("fleet_") else {
        return false;
    };
    suffix.len() == 32 && suffix.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Summary of an atomic `from_mesh_id -> to_mesh_id` migration including retired links & tokens.
#[derive(Debug, Default)]
pub struct MigrateMeshScopeOutcome {
    pub migrated_agents: Vec<AgentSummary>,
    pub migrated_schedules: Vec<ScheduleSpec>,
    /// Retired `connected_hosts` rows: `(mesh_id, registration_id, host_id)`.
    pub retired_registrations: Vec<(String, String, Option<String>)>,
    pub revoked_token_count: usize,
}

/// Summary of automatic duplicate/zombie Fleet cleanup on startup or `SyncMeshMembers`.
#[derive(Debug, Default)]
pub struct ZombieFleetCleanupReport {
    /// Deleted `connected_hosts` rows: `(mesh_id, registration_id, host_id)`.
    pub removed_registrations: Vec<(String, String, Option<String>)>,
    /// Retired zombie meshes: `(from_mesh_id, to_mesh_id)`.
    pub retired_meshes: Vec<(String, String)>,
    /// Any mesh_ids whose active `mesh_tokens` were revoked (including duplicate token dedup).
    pub revoked_token_meshes: Vec<String>,
    pub migrated_agents: Vec<AgentSummary>,
    pub migrated_schedules: Vec<ScheduleSpec>,
    pub revoked_token_count: usize,
}

impl ZombieFleetCleanupReport {
    pub fn has_changes(&self) -> bool {
        !self.removed_registrations.is_empty()
            || !self.retired_meshes.is_empty()
            || !self.revoked_token_meshes.is_empty()
            || !self.migrated_agents.is_empty()
            || !self.migrated_schedules.is_empty()
            || self.revoked_token_count > 0
    }
}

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
    /// without altering `updated_at` timestamps or sidebar ordering, while retiring all
    /// `connected_hosts`, `mesh_tombstones`, and active `mesh_tokens` left under `from_mesh_id`.
    pub fn migrate_mesh_scope(
        &self,
        from_mesh_id: &str,
        to_mesh_id: &str,
    ) -> Result<(Vec<AgentSummary>, Vec<ScheduleSpec>), StoreError> {
        let outcome = self.migrate_mesh_scope_with_cleanup(from_mesh_id, to_mesh_id, Utc::now())?;
        Ok((outcome.migrated_agents, outcome.migrated_schedules))
    }

    /// Full atomic `from_mesh_id -> to_mesh_id` migration returning retired registrations and
    /// revoked token counts so callers can immediately abort obsolete `LiveHostLink` tasks and
    /// disconnect live sessions authenticated with revoked tokens.
    pub fn migrate_mesh_scope_with_cleanup(
        &self,
        from_mesh_id: &str,
        to_mesh_id: &str,
        now: DateTime<Utc>,
    ) -> Result<MigrateMeshScopeOutcome, StoreError> {
        let from_clean = from_mesh_id.trim();
        let to_clean = to_mesh_id.trim();
        if from_clean.is_empty() || to_clean.is_empty() || from_clean == to_clean {
            return Ok(MigrateMeshScopeOutcome::default());
        }
        let (migrated_agent_ids, migrated_schedule_ids, retired_registrations, revoked_token_count) = {
            let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let (agent_ids, sched_ids, retired_regs, revoked) =
                retire_mesh_in_tx(&tx, from_clean, to_clean, now)?;
            tx.commit()?;
            (agent_ids, sched_ids, retired_regs, revoked)
        };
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
        Ok(MigrateMeshScopeOutcome {
            migrated_agents,
            migrated_schedules,
            retired_registrations,
            revoked_token_count,
        })
    }

    /// Look up whether `mesh_id` was previously retired/migrated onto a canonical replacement
    /// mesh (following chained retirements up to 8 hops). Used to block stale/un-updated clients
    /// from resurrecting retired zombie Fleets via `IssueMeshToken` / `SyncMeshMembers`.
    pub fn get_retired_mesh_target(&self, mesh_id: &str) -> Result<Option<String>, StoreError> {
        let start = mesh_id.trim();
        if start.is_empty() || start == DEFAULT_MESH_ID {
            return Ok(None);
        }
        let conn = self.read_conn()?;
        let mut current = start.to_string();
        let mut hops = 0u8;
        let mut resolved: Option<String> = None;
        while hops < 8 {
            let next: Option<String> = conn
                .query_row(
                    "SELECT to_mesh_id FROM retired_meshes WHERE from_mesh_id = ?1",
                    params![current],
                    |r| r.get::<_, String>(0),
                )
                .optional()?;
            let Some(target) = next.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) else {
                break;
            };
            if target == start || target == current {
                break;
            }
            resolved = Some(target.clone());
            current = target;
            hops += 1;
        }
        Ok(resolved)
    }

    pub fn list_retired_meshes(&self) -> Result<HashMap<String, String>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare("SELECT from_mesh_id, to_mesh_id FROM retired_meshes")?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        let mut out = HashMap::new();
        for row in rows {
            let (from, to) = row?;
            out.insert(from, to);
        }
        Ok(out)
    }

    /// Automatic, zero-regression cleanup of duplicate `connected_hosts` rows, duplicate or orphan
    /// inbound `mesh_tokens`, legacy `"default"` shadow rows, and superseded zombie Fleet meshes
    /// (both on daemon startup after an upgrade and on declarative `SyncMeshMembers`).
    ///
    /// Legitimate multi-tenant meshes on a shared host (e.g., Alice's mesh and Bob's mesh with
    /// distinct peers, running agents, or an actively connected human Master session) are strictly
    /// preserved.
    pub fn cleanup_duplicate_and_zombie_fleets(
        &self,
        self_host_id: &str,
        authoritative_mesh_id: Option<&str>,
        removed_host_ids: &HashSet<String>,
        active_session_meshes: &HashSet<String>,
        now: DateTime<Utc>,
    ) -> Result<ZombieFleetCleanupReport, StoreError> {
        let clean_self = self_host_id.trim();
        let clean_auth = authoritative_mesh_id
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let now_ms = now.timestamp_millis().max(1);

        let (
            removed_registrations,
            retired_meshes,
            revoked_token_meshes,
            migrated_agent_ids,
            migrated_schedule_ids,
            revoked_token_count,
        ) = {
            let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

            let all_rows: Vec<StoredConnectedHost> = {
                let mut stmt =
                    tx.prepare(&format!("{SELECT_CONNECTED_HOST} ORDER BY created_at ASC"))?;
                let rows = stmt.query_map([], map_connected_host_row)?;
                rows.collect::<Result<Vec<_>, _>>()?
            };

            let mut removed_regs: Vec<(String, String, Option<String>)> = Vec::new();
            let mut by_mesh: BTreeMap<String, Vec<StoredConnectedHost>> = BTreeMap::new();
            let mut revoked_token_mesh_set: HashSet<String> = HashSet::new();
            let mut revoked_tokens_total = 0usize;

            // Step A1: drop self-registrations and deduplicate connected_hosts within each mesh_id.
            for row in all_rows {
                if !clean_self.is_empty()
                    && row.host_id.as_deref().map(str::trim) == Some(clean_self)
                {
                    tx.execute(
                        "DELETE FROM connected_hosts WHERE registration_id = ?1",
                        params![row.registration_id],
                    )?;
                    removed_regs.push((row.mesh_id, row.registration_id, row.host_id));
                    continue;
                }
                by_mesh.entry(row.mesh_id.clone()).or_default().push(row);
            }

            let mut kept_by_mesh: BTreeMap<String, Vec<StoredConnectedHost>> = BTreeMap::new();
            for (mesh_id, mut rows) in by_mesh {
                rows.sort_by_key(|r| {
                    (
                        Reverse(r.enabled),
                        Reverse(r.host_id.as_deref().is_some_and(|s| !s.trim().is_empty())),
                        Reverse(r.token_id.as_deref().is_some_and(|s| !s.trim().is_empty())),
                        Reverse(r.updated_at_ms),
                        Reverse(r.updated_at.timestamp_millis()),
                        r.registration_id.clone(),
                    )
                });
                let mut seen_hosts: HashSet<String> = HashSet::new();
                let mut seen_pubkeys: HashSet<String> = HashSet::new();
                let mut kept = Vec::new();
                for row in rows {
                    let hid_norm = row
                        .host_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(ToOwned::to_owned);
                    let pk_norm = {
                        let pk = row.daemon_pubkey_b64.trim();
                        (!pk.is_empty()).then(|| pk.to_string())
                    };
                    let dup_host = hid_norm
                        .as_ref()
                        .is_some_and(|hid| seen_hosts.contains(hid));
                    let dup_pk = pk_norm.as_ref().is_some_and(|pk| seen_pubkeys.contains(pk));
                    if dup_host || dup_pk {
                        tx.execute(
                            "DELETE FROM connected_hosts WHERE registration_id = ?1",
                            params![row.registration_id],
                        )?;
                        removed_regs.push((row.mesh_id, row.registration_id, row.host_id));
                    } else {
                        if let Some(hid) = hid_norm {
                            seen_hosts.insert(hid);
                        }
                        if let Some(pk) = pk_norm {
                            seen_pubkeys.insert(pk);
                        }
                        kept.push(row);
                    }
                }
                if !kept.is_empty() {
                    kept_by_mesh.insert(mesh_id, kept);
                }
            }

            // Step A2: load all active `mesh_tokens`, drop self-peer tokens, and deduplicate
            // multiple active tokens for the exact same `(mesh_id, peer_host_id)` (keeping newest).
            let all_active_tokens: Vec<StoredMeshToken> = {
                let mut stmt = tx.prepare(&format!(
                    "{SELECT_MESH_TOKEN} WHERE revoked_at IS NULL ORDER BY created_at DESC, token_id ASC"
                ))?;
                let rows = stmt.query_map([], map_mesh_token_row)?;
                let mut out = Vec::new();
                for row in rows {
                    let tok = row?;
                    if tok.is_active_at(now) {
                        out.push(tok);
                    }
                }
                out
            };
            let mut active_tokens_by_mesh: BTreeMap<String, Vec<StoredMeshToken>> = BTreeMap::new();
            let mut seen_tok_key: HashSet<(String, String)> = HashSet::new();
            for tok in all_active_tokens {
                let peer_clean = tok.peer_host_id.trim().to_string();
                let mesh_clean = tok.mesh_id.trim().to_string();
                let is_self_tok = !clean_self.is_empty() && peer_clean == clean_self;
                let is_dup_tok = !seen_tok_key.insert((mesh_clean.clone(), peer_clean));
                if is_self_tok || is_dup_tok {
                    let affected = tx.execute(
                        "UPDATE mesh_tokens SET revoked_at = ?1 WHERE token_id = ?2 AND revoked_at IS NULL",
                        params![now.to_rfc3339(), tok.token_id],
                    )?;
                    if affected > 0 {
                        revoked_tokens_total += affected;
                        revoked_token_mesh_set.insert(mesh_clean);
                    }
                } else {
                    active_tokens_by_mesh
                        .entry(mesh_clean)
                        .or_default()
                        .push(tok);
                }
            }

            // Step B1: remove legacy `"default"` shadow rows for any peer already present in an
            // enabled scoped mesh (`mesh_id != "default"`). Distinct legacy peers are untouched.
            let mut scoped_host_ids: HashSet<String> = HashSet::new();
            let mut scoped_pubkeys: HashSet<String> = HashSet::new();
            for (mesh_id, rows) in &kept_by_mesh {
                if mesh_id == DEFAULT_MESH_ID {
                    continue;
                }
                for r in rows.iter().filter(|r| r.enabled) {
                    if let Some(hid) = r
                        .host_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        scoped_host_ids.insert(hid.to_string());
                    }
                    let pk = r.daemon_pubkey_b64.trim();
                    if !pk.is_empty() {
                        scoped_pubkeys.insert(pk.to_string());
                    }
                }
            }
            if (!scoped_host_ids.is_empty() || !scoped_pubkeys.is_empty())
                && let Some(default_rows) = kept_by_mesh.get_mut(DEFAULT_MESH_ID)
            {
                let mut surviving = Vec::with_capacity(default_rows.len());
                for row in default_rows.drain(..) {
                    let shadows_host = row
                        .host_id
                        .as_deref()
                        .map(str::trim)
                        .is_some_and(|hid| scoped_host_ids.contains(hid));
                    let shadows_pk = scoped_pubkeys.contains(row.daemon_pubkey_b64.trim());
                    if shadows_host || shadows_pk {
                        tx.execute(
                            "DELETE FROM connected_hosts WHERE registration_id = ?1",
                            params![row.registration_id],
                        )?;
                        removed_regs.push((row.mesh_id, row.registration_id, row.host_id));
                    } else {
                        surviving.push(row);
                    }
                }
                *default_rows = surviving;
            }

            // Step B2: enforce previously persisted `retired_meshes` tombstones on any lingering
            // connected_hosts or active mesh_tokens.
            let mut retired_meshes: Vec<(String, String)> = Vec::new();
            let mut migrated_agent_ids: Vec<String> = Vec::new();
            let mut migrated_schedule_ids: Vec<String> = Vec::new();
            let existing_retired = collect_retired_meshes_in_tx(&tx)?;
            let mut already_retired_to_enforce: Vec<(String, String)> = Vec::new();
            for (from_m, to_m) in &existing_retired {
                let has_rows = kept_by_mesh.get(from_m).is_some_and(|v| !v.is_empty());
                let has_toks = active_tokens_by_mesh
                    .get(from_m)
                    .is_some_and(|v| !v.is_empty());
                if has_rows || has_toks {
                    already_retired_to_enforce.push((from_m.clone(), to_m.clone()));
                }
            }
            for (from_m, to_m) in already_retired_to_enforce {
                let (ag_ids, sc_ids, retired_regs, revoked) =
                    retire_mesh_in_tx(&tx, &from_m, &to_m, now)?;
                kept_by_mesh.remove(&from_m);
                active_tokens_by_mesh.remove(&from_m);
                migrated_agent_ids.extend(ag_ids);
                migrated_schedule_ids.extend(sc_ids);
                removed_regs.extend(retired_regs);
                if revoked > 0 {
                    revoked_tokens_total += revoked;
                    revoked_token_mesh_set.insert(from_m.clone());
                }
                retired_meshes.push((from_m, to_m));
            }

            // Step C: build unified per-mesh peer inventory from BOTH `connected_hosts` AND active
            // `mesh_tokens` so orphan inbound zombie tokens (even with 0 connected_hosts rows on
            // this daemon) and auth-heal-bumped zombie subsets are cleanly retired.
            let mut scoped_mesh_set: HashSet<String> = HashSet::new();
            for m in kept_by_mesh.keys() {
                if m != DEFAULT_MESH_ID {
                    scoped_mesh_set.insert(m.clone());
                }
            }
            for m in active_tokens_by_mesh.keys() {
                if m != DEFAULT_MESH_ID {
                    scoped_mesh_set.insert(m.clone());
                }
            }
            let mut scoped_mesh_ids: Vec<String> = scoped_mesh_set.into_iter().collect();
            scoped_mesh_ids.sort();

            let candidate_pairs: Vec<(String, String)> = if scoped_mesh_ids.len() >= 2
                || (clean_auth.is_some_and(|a| a != DEFAULT_MESH_ID) && !scoped_mesh_ids.is_empty())
            {
                let usage_by_mesh = collect_mesh_usage_stats_in_tx(&tx)?;
                let tombstones_by_mesh = collect_mesh_tombstones_in_tx(&tx)?;

                struct MeshInventory {
                    host_ids: HashSet<String>,
                    pubkeys: HashSet<String>,
                    has_connected_hosts: bool,
                    has_active_tokens: bool,
                    max_updated_at_ms: i64,
                    max_db_ts_ms: i64,
                    peer_count: usize,
                }

                let mut inventories: HashMap<String, MeshInventory> = HashMap::new();
                for mid in &scoped_mesh_ids {
                    let rows = kept_by_mesh.get(mid).map(Vec::as_slice).unwrap_or(&[]);
                    let toks = active_tokens_by_mesh
                        .get(mid)
                        .map(Vec::as_slice)
                        .unwrap_or(&[]);
                    let mut host_ids: HashSet<String> = HashSet::new();
                    let mut pubkeys: HashSet<String> = HashSet::new();
                    let mut max_updated_at_ms = 0i64;
                    let mut max_db_ts_ms = 0i64;
                    let mut enabled_rows = 0usize;
                    for r in rows {
                        max_updated_at_ms = max_updated_at_ms.max(r.updated_at_ms);
                        max_db_ts_ms = max_db_ts_ms.max(r.updated_at.timestamp_millis());
                        if r.enabled {
                            enabled_rows += 1;
                            if let Some(hid) = r
                                .host_id
                                .as_deref()
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                            {
                                host_ids.insert(hid.to_string());
                            }
                            let pk = r.daemon_pubkey_b64.trim();
                            if !pk.is_empty() {
                                pubkeys.insert(pk.to_string());
                            }
                        }
                    }
                    for tok in toks {
                        max_db_ts_ms = max_db_ts_ms.max(tok.created_at.timestamp_millis());
                        let pid = tok.peer_host_id.trim();
                        if !pid.is_empty() {
                            host_ids.insert(pid.to_string());
                        }
                    }
                    let peer_count = host_ids.len().max(pubkeys.len());
                    inventories.insert(
                        mid.clone(),
                        MeshInventory {
                            host_ids,
                            pubkeys,
                            has_connected_hosts: enabled_rows > 0,
                            has_active_tokens: !toks.is_empty(),
                            max_updated_at_ms,
                            max_db_ts_ms,
                            peer_count,
                        },
                    );
                }

                let mut pairs: Vec<(String, String)> = Vec::new();
                let can_retire_into = |other_mesh: &str,
                                       other_inv: &MeshInventory,
                                       winner_mesh: &str,
                                       winner_inv: &MeshInventory,
                                       winner_max_ts: i64,
                                       covered_hosts: &HashSet<String>,
                                       covered_pks: &HashSet<String>,
                                       is_authoritative_sync: bool|
                 -> bool {
                    if other_mesh == winner_mesh
                        || other_mesh == DEFAULT_MESH_ID
                        || active_session_meshes.contains(other_mesh)
                        || other_inv.peer_count == 0
                    {
                        return false;
                    }
                    // Every connected_host row AND every active inbound mesh_token in `other_mesh`
                    // must be covered by `winner_mesh` (or its explicit tombstones / removed_hosts).
                    let rows_covered = kept_by_mesh
                        .get(other_mesh)
                        .map(Vec::as_slice)
                        .unwrap_or(&[])
                        .iter()
                        .all(|r| {
                            let hid_hit = r
                                .host_id
                                .as_deref()
                                .map(str::trim)
                                .is_some_and(|hid| covered_hosts.contains(hid));
                            let pk_hit = covered_pks.contains(r.daemon_pubkey_b64.trim());
                            hid_hit || pk_hit
                        });
                    let toks_covered = active_tokens_by_mesh
                        .get(other_mesh)
                        .map(Vec::as_slice)
                        .unwrap_or(&[])
                        .iter()
                        .all(|tok| covered_hosts.contains(tok.peer_host_id.trim()));
                    if !rows_covered || !toks_covered {
                        return false;
                    }

                    let stats = usage_by_mesh.get(other_mesh).copied().unwrap_or_default();
                    if stats.running_agents > 0 {
                        return false;
                    }
                    let winner_stats = usage_by_mesh.get(winner_mesh).copied().unwrap_or_default();
                    let empty_zombie_shell =
                        stats.non_archived_agents == 0 && stats.active_schedules == 0;
                    let winner_has_state =
                        winner_stats.non_archived_agents > 0 || winner_stats.active_schedules > 0;
                    let both_auto_fleet = is_auto_generated_fleet_mesh_id(other_mesh)
                        && is_auto_generated_fleet_mesh_id(winner_mesh);
                    if !both_auto_fleet {
                        return empty_zombie_shell
                            && other_inv.has_connected_hosts
                            && other_inv.max_updated_at_ms < winner_max_ts;
                    }

                    let other_is_orphan_tokens_only = !other_inv.has_connected_hosts
                        && other_inv.has_active_tokens
                        && winner_inv.has_connected_hosts;
                    let winner_is_strict_superset = winner_inv.peer_count > other_inv.peer_count;

                    if other_is_orphan_tokens_only {
                        return true;
                    }
                    if winner_is_strict_superset
                        && (empty_zombie_shell
                            || winner_has_state
                            || other_inv.max_updated_at_ms <= winner_max_ts)
                    {
                        return true;
                    }
                    if other_inv.max_updated_at_ms < winner_max_ts {
                        return true;
                    }
                    if empty_zombie_shell && winner_has_state {
                        return true;
                    }
                    let _ = is_authoritative_sync;
                    empty_zombie_shell
                        && other_inv.max_updated_at_ms == winner_max_ts
                        && other_inv.max_db_ts_ms < winner_inv.max_db_ts_ms
                };

                if let Some(auth_mesh) = clean_auth.filter(|m| *m != DEFAULT_MESH_ID) {
                    let auth_inv = inventories.get(auth_mesh);
                    let mut covered_hosts: HashSet<String> =
                        auth_inv.map(|inv| inv.host_ids.clone()).unwrap_or_default();
                    let covered_pks: HashSet<String> =
                        auth_inv.map(|inv| inv.pubkeys.clone()).unwrap_or_default();
                    let mut auth_max_ts = auth_inv.map(|inv| inv.max_updated_at_ms).unwrap_or(0);
                    for hid in removed_host_ids {
                        let clean = hid.trim();
                        if !clean.is_empty() {
                            covered_hosts.insert(clean.to_string());
                        }
                    }
                    if let Some(tomb_map) = tombstones_by_mesh.get(auth_mesh) {
                        for (hid, ts) in tomb_map {
                            covered_hosts.insert(hid.clone());
                            auth_max_ts = auth_max_ts.max(*ts);
                        }
                    }
                    let fallback_inv = MeshInventory {
                        host_ids: covered_hosts.clone(),
                        pubkeys: covered_pks.clone(),
                        has_connected_hosts: auth_inv.is_some_and(|i| i.has_connected_hosts),
                        has_active_tokens: auth_inv.is_some_and(|i| i.has_active_tokens),
                        max_updated_at_ms: auth_max_ts,
                        max_db_ts_ms: now_ms,
                        peer_count: covered_hosts.len().max(covered_pks.len()),
                    };
                    let winner_ref = auth_inv.unwrap_or(&fallback_inv);
                    if (auth_max_ts > 0 || !covered_hosts.is_empty())
                        && (!covered_hosts.is_empty() || !covered_pks.is_empty())
                    {
                        for other_mesh in &scoped_mesh_ids {
                            if let Some(other_inv) = inventories.get(other_mesh)
                                && can_retire_into(
                                    other_mesh,
                                    other_inv,
                                    auth_mesh,
                                    winner_ref,
                                    auth_max_ts,
                                    &covered_hosts,
                                    &covered_pks,
                                    true,
                                )
                            {
                                pairs.push((other_mesh.clone(), auth_mesh.to_string()));
                            }
                        }
                    }
                } else {
                    // Startup pass: rank meshes by (has_connected_hosts, peer_count, active_agents,
                    // max_updated_at_ms, max_db_ts_ms) so full active Fleets ALWAYS outrank
                    // partial zombie subsets or orphan inbound token shells even if an old client
                    // auth-healed the zombie recently.
                    let mut ranked: Vec<(String, bool, usize, bool, i64, i64)> = scoped_mesh_ids
                        .iter()
                        .filter_map(|mid| {
                            let inv = inventories.get(mid)?;
                            let has_agents = usage_by_mesh
                                .get(mid)
                                .is_some_and(|s| s.non_archived_agents > 0);
                            Some((
                                mid.clone(),
                                inv.has_connected_hosts,
                                inv.peer_count,
                                has_agents,
                                inv.max_updated_at_ms,
                                inv.max_db_ts_ms,
                            ))
                        })
                        .collect();
                    ranked.sort_by(|a, b| {
                        b.1.cmp(&a.1)
                            .then_with(|| b.2.cmp(&a.2))
                            .then_with(|| b.3.cmp(&a.3))
                            .then_with(|| b.4.cmp(&a.4))
                            .then_with(|| b.5.cmp(&a.5))
                            .then_with(|| a.0.cmp(&b.0))
                    });
                    let mut retired_set: HashSet<String> = HashSet::new();
                    for (other_mesh, _, _, _, _, _) in ranked.iter().rev() {
                        if retired_set.contains(other_mesh) {
                            continue;
                        }
                        let Some(other_inv) = inventories.get(other_mesh) else {
                            continue;
                        };
                        for (winner_mesh, winner_has_hosts, winner_peers, _, winner_max_ts, _) in
                            &ranked
                        {
                            if winner_mesh == other_mesh
                                || retired_set.contains(winner_mesh)
                                || (!*winner_has_hosts && *winner_peers == 0)
                            {
                                continue;
                            }
                            let Some(winner_inv) = inventories.get(winner_mesh) else {
                                continue;
                            };
                            let mut covered_hosts = winner_inv.host_ids.clone();
                            let covered_pks = winner_inv.pubkeys.clone();
                            if let Some(tomb_map) = tombstones_by_mesh.get(winner_mesh) {
                                for hid in tomb_map.keys() {
                                    covered_hosts.insert(hid.clone());
                                }
                            }
                            if can_retire_into(
                                other_mesh,
                                other_inv,
                                winner_mesh,
                                winner_inv,
                                *winner_max_ts,
                                &covered_hosts,
                                &covered_pks,
                                false,
                            ) {
                                retired_set.insert(other_mesh.clone());
                                pairs.push((other_mesh.clone(), winner_mesh.clone()));
                                break;
                            }
                        }
                    }
                }
                pairs
            } else {
                Vec::new()
            };

            for (from_mesh, to_mesh) in candidate_pairs {
                let (ag_ids, sc_ids, retired_regs, revoked) =
                    retire_mesh_in_tx(&tx, &from_mesh, &to_mesh, now)?;
                migrated_agent_ids.extend(ag_ids);
                migrated_schedule_ids.extend(sc_ids);
                removed_regs.extend(retired_regs);
                if revoked > 0 {
                    revoked_tokens_total += revoked;
                    revoked_token_mesh_set.insert(from_mesh.clone());
                }
                retired_meshes.push((from_mesh, to_mesh));
            }

            tx.commit()?;
            let mut revoked_meshes: Vec<String> = revoked_token_mesh_set.into_iter().collect();
            revoked_meshes.sort();
            (
                removed_regs,
                retired_meshes,
                revoked_meshes,
                migrated_agent_ids,
                migrated_schedule_ids,
                revoked_tokens_total,
            )
        };

        let _ = self.prune_expired_mesh_tokens(now);

        let mut migrated_agents = Vec::with_capacity(migrated_agent_ids.len());
        let mut seen_agents = HashSet::new();
        for aid in migrated_agent_ids {
            if seen_agents.insert(aid.clone())
                && let Some(ag) = self.get_agent(&aid)?
            {
                migrated_agents.push(ag);
            }
        }
        let mut migrated_schedules = Vec::with_capacity(migrated_schedule_ids.len());
        let mut seen_scheds = HashSet::new();
        for sid in migrated_schedule_ids {
            if seen_scheds.insert(sid.clone())
                && let Some(sc) = self.get_schedule(&sid)?
            {
                migrated_schedules.push(sc);
            }
        }

        Ok(ZombieFleetCleanupReport {
            removed_registrations,
            retired_meshes,
            revoked_token_meshes,
            migrated_agents,
            migrated_schedules,
            revoked_token_count,
        })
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

#[derive(Debug, Default, Clone, Copy)]
struct MeshUsageStats {
    non_archived_agents: usize,
    running_agents: usize,
    latest_agent_updated_ms: i64,
    active_schedules: usize,
}

fn collect_mesh_usage_stats_in_tx(
    tx: &rusqlite::Transaction<'_>,
) -> Result<HashMap<String, MeshUsageStats>, StoreError> {
    let mut stats: HashMap<String, MeshUsageStats> = HashMap::new();
    {
        let mut stmt =
            tx.prepare("SELECT labels_json, status_json, archived_at, updated_at FROM agents")?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, Option<String>>(2)?,
                r.get::<_, String>(3)?,
            ))
        })?;
        for row in rows {
            let (raw_labels, raw_status, archived_at, updated_s) = row?;
            let Ok(labels) = serde_json::from_str::<HashMap<String, String>>(&raw_labels) else {
                continue;
            };
            let Some(mesh_id) = labels
                .get(orbit_protocol::LABEL_MESH_ID)
                .map(|v| v.trim())
                .filter(|v| !v.is_empty())
            else {
                continue;
            };
            let entry = stats.entry(mesh_id.to_string()).or_default();
            if archived_at.is_none() {
                entry.non_archived_agents += 1;
                let updated_ms = parse_ts(&updated_s).timestamp_millis().max(0);
                entry.latest_agent_updated_ms = entry.latest_agent_updated_ms.max(updated_ms);
                if let Ok(status) = serde_json::from_str::<AgentStatus>(&raw_status)
                    && matches!(
                        status,
                        AgentStatus::Initializing
                            | AgentStatus::Running { .. }
                            | AgentStatus::AutonomousWakeup { .. }
                            | AgentStatus::Waiting { .. }
                            | AgentStatus::AwaitingPermission { .. }
                    )
                {
                    entry.running_agents += 1;
                }
            }
        }
    }
    {
        let mut stmt = tx.prepare(
            "SELECT status, mesh_scope_json FROM schedules WHERE mesh_scope_json IS NOT NULL",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?))
        })?;
        for row in rows {
            let (status_s, raw_scope) = row?;
            let Some(raw) = raw_scope else {
                continue;
            };
            let Ok(scope) = serde_json::from_str::<orbit_protocol::MeshScope>(&raw) else {
                continue;
            };
            let mesh_id = scope.mesh_id.trim();
            if mesh_id.is_empty() {
                continue;
            }
            if !matches!(status_s.as_str(), "paused" | "completed") {
                stats
                    .entry(mesh_id.to_string())
                    .or_default()
                    .active_schedules += 1;
            }
        }
    }
    Ok(stats)
}

fn collect_mesh_tombstones_in_tx(
    tx: &rusqlite::Transaction<'_>,
) -> Result<HashMap<String, HashMap<String, i64>>, StoreError> {
    let mut map: HashMap<String, HashMap<String, i64>> = HashMap::new();
    let mut stmt = tx.prepare("SELECT mesh_id, host_id, deleted_at_ms FROM mesh_tombstones")?;
    let rows = stmt.query_map([], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, i64>(2)?,
        ))
    })?;
    for row in rows {
        let (mesh_id, host_id, deleted_at_ms) = row?;
        let mid = mesh_id.trim();
        let hid = host_id.trim();
        if !mid.is_empty() && !hid.is_empty() {
            map.entry(mid.to_string())
                .or_default()
                .insert(hid.to_string(), deleted_at_ms);
        }
    }
    Ok(map)
}

fn collect_retired_meshes_in_tx(
    tx: &rusqlite::Transaction<'_>,
) -> Result<HashMap<String, String>, StoreError> {
    let mut map: HashMap<String, String> = HashMap::new();
    let mut stmt = tx.prepare("SELECT from_mesh_id, to_mesh_id FROM retired_meshes")?;
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
    for row in rows {
        let (from, to) = row?;
        let f = from.trim();
        let t = to.trim();
        if !f.is_empty() && !t.is_empty() && f != t {
            map.insert(f.to_string(), t.to_string());
        }
    }
    Ok(map)
}

#[allow(clippy::type_complexity)]
fn retire_mesh_in_tx(
    tx: &rusqlite::Transaction<'_>,
    from_clean: &str,
    to_clean: &str,
    now: DateTime<Utc>,
) -> Result<
    (
        Vec<String>,
        Vec<String>,
        Vec<(String, String, Option<String>)>,
        usize,
    ),
    StoreError,
> {
    // Resolve any chained retirement target (e.g. A -> B -> C) without looping.
    let mut canonical_to = to_clean.to_string();
    let mut hops = 0u8;
    while hops < 8 {
        let next: Option<String> = tx
            .query_row(
                "SELECT to_mesh_id FROM retired_meshes WHERE from_mesh_id = ?1",
                params![canonical_to],
                |r| r.get::<_, String>(0),
            )
            .optional()?;
        let Some(target) = next.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) else {
            break;
        };
        if target == from_clean || target == canonical_to {
            break;
        }
        canonical_to = target;
        hops += 1;
    }

    let mut migrated_agent_ids: Vec<String> = Vec::new();
    let mut migrated_schedule_ids: Vec<String> = Vec::new();

    let agent_rows: Vec<(String, String)> = {
        let mut stmt = tx.prepare("SELECT agent_id, labels_json FROM agents")?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    for (agent_id, raw_labels) in agent_rows {
        let Ok(mut labels) = serde_json::from_str::<HashMap<String, String>>(&raw_labels) else {
            continue;
        };
        if labels.get(orbit_protocol::LABEL_MESH_ID).map(|v| v.trim()) == Some(from_clean) {
            labels.insert(
                orbit_protocol::LABEL_MESH_ID.to_string(),
                canonical_to.clone(),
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
            scope.mesh_id = canonical_to.clone();
            let next_json = serde_json::to_string(&scope)?;
            tx.execute(
                "UPDATE schedules SET mesh_scope_json = ?1 WHERE schedule_id = ?2",
                params![next_json, schedule_id],
            )?;
            migrated_schedule_ids.push(schedule_id);
        }
    }

    let retired_registrations: Vec<(String, String, Option<String>)> = {
        let mut stmt = tx.prepare(
            "SELECT mesh_id, registration_id, host_id FROM connected_hosts WHERE mesh_id = ?1",
        )?;
        let rows = stmt.query_map(params![from_clean], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, Option<String>>(2)?,
            ))
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    tx.execute(
        "DELETE FROM connected_hosts WHERE mesh_id = ?1",
        params![from_clean],
    )?;
    tx.execute(
        "DELETE FROM mesh_tombstones WHERE mesh_id = ?1",
        params![from_clean],
    )?;
    let revoked_token_count = tx.execute(
        "UPDATE mesh_tokens SET revoked_at = ?1 WHERE mesh_id = ?2 AND revoked_at IS NULL",
        params![now.to_rfc3339(), from_clean],
    )?;

    // Record persistent retirement fence so stale/un-updated clients cannot resurrect `from_clean`.
    if from_clean != DEFAULT_MESH_ID && from_clean != canonical_to {
        tx.execute(
            "DELETE FROM retired_meshes WHERE from_mesh_id = ?1",
            params![canonical_to],
        )?;
        tx.execute(
            "UPDATE retired_meshes SET to_mesh_id = ?1 WHERE to_mesh_id = ?2 AND from_mesh_id != ?1",
            params![canonical_to, from_clean],
        )?;
        tx.execute(
            "INSERT INTO retired_meshes (from_mesh_id, to_mesh_id, retired_at)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(from_mesh_id) DO UPDATE SET
                to_mesh_id = excluded.to_mesh_id,
                retired_at = excluded.retired_at",
            params![from_clean, canonical_to, now.to_rfc3339()],
        )?;
    }

    Ok((
        migrated_agent_ids,
        migrated_schedule_ids,
        retired_registrations,
        revoked_token_count,
    ))
}
