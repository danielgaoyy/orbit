//! Orchestration persistence layer inside `OrbitStore` (SQLite WAL):
//! - Durable finish subscriptions (cross-restart & cross-host)
//! - Host-scoped Agent Profiles
//! - Unified Cron Schedules & Heartbeats + Run Logs
//! - Daemon-to-Daemon Connected Hosts registry
//! - Idempotency request receipts
//! - Provider-native subagent descriptors & read-only timelines

use std::collections::HashMap;

use chrono::{DateTime, Utc};
use orbit_protocol::{
    AgentProfile, AgentStatus, AgentSummary, AttentionState, McpToolPolicy, MeshScope,
    MeshTokenSummary, ProviderKind, ProviderSubagentDescriptor, ProviderSubagentEvent,
    ProviderSubagentStatus, ReasoningEffort, ScheduleKind, ScheduleRunRecord, ScheduleRunStatus,
    ScheduleSpec, ScheduleStatus, ScheduleTarget, SessionMode, TimelinePayload, ToolCallDetail,
    ToolCallStatus, WorkspaceSetupStatus, WorkspaceSummary,
};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::{OrbitStore, StoreError, map_agent_row, map_workspace_row, parse_ts};

/// Persisted finish/permission observation intent for an orchestrating caller.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredFinishSubscription {
    pub id: String,
    pub caller_agent_id: String,
    pub child_agent_id: String,
    pub target_host_id: Option<String>,
    pub require_parent_owner: bool,
    pub delivered_perm_ids: Vec<String>,
    pub created_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_settled_seq: Option<u64>,
}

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

/// Result of checking or reserving an idempotency key in `request_receipts`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReceiptOutcome {
    /// Key was absent and has now been atomically reserved as `pending`.
    Reserved,
    /// Identical request already committed; contains serialized result JSON.
    Committed(String),
    /// Identical request is still pending (in flight or interrupted before commit).
    PendingInFlight,
    /// Same key was reused with different request parameters.
    Conflict,
}

pub(crate) fn migrate_orchestration_schema(
    conn: &rusqlite::Connection,
    cols: &mut crate::ColumnCache,
) -> Result<(), StoreError> {
    // Non-destructive column additions for pre-existing v1/v2 databases checked via cached PRAGMA table_info
    for (table, col, col_def) in [
        ("workspaces", "source_cwd", "TEXT"),
        ("workspaces", "base_ref", "TEXT"),
        ("workspaces", "parent_workspace_id", "TEXT"),
        ("workspaces", "archived_at", "TEXT"),
        ("workspaces", "background", "INTEGER NOT NULL DEFAULT 0"),
        ("workspaces", "setup_status", "TEXT NOT NULL DEFAULT 'idle'"),
        ("agents", "parent_host_id", "TEXT"),
        ("agents", "archived_at", "TEXT"),
        ("agents", "background", "INTEGER NOT NULL DEFAULT 0"),
        ("agents", "auto_archive", "INTEGER NOT NULL DEFAULT 0"),
        ("agents", "profile_id", "TEXT"),
        ("agents", "extra_dirs_json", "TEXT NOT NULL DEFAULT '[]'"),
        ("agents", "labels_json", "TEXT NOT NULL DEFAULT '{}'"),
        ("agents", "attention_state", "TEXT NOT NULL DEFAULT 'none'"),
        ("agents", "last_activity_at", "TEXT"),
    ] {
        cols.ensure_column(conn, table, col, col_def)?;
    }

    conn.execute_batch(
        "
        CREATE TABLE IF NOT EXISTS finish_subscriptions (
            id                      TEXT PRIMARY KEY,
            caller_agent_id         TEXT NOT NULL,
            child_agent_id          TEXT NOT NULL,
            target_host_id          TEXT,
            require_parent_owner    INTEGER NOT NULL DEFAULT 1,
            delivered_perm_ids_json TEXT NOT NULL DEFAULT '[]',
            created_at              TEXT NOT NULL,
            min_settled_seq         INTEGER
        );

        CREATE INDEX IF NOT EXISTS idx_finsub_pair
            ON finish_subscriptions(caller_agent_id, child_agent_id, target_host_id);

        CREATE TABLE IF NOT EXISTS agent_profiles (
            profile_id           TEXT PRIMARY KEY,
            name                 TEXT NOT NULL UNIQUE,
            provider_json        TEXT NOT NULL,
            model                TEXT,
            effort_json          TEXT,
            mode_json            TEXT NOT NULL,
            when_to_use          TEXT NOT NULL DEFAULT '',
            system_prompt_append TEXT,
            mcp_policy_json      TEXT NOT NULL DEFAULT '{}',
            created_at           TEXT NOT NULL,
            updated_at           TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS schedules (
            schedule_id      TEXT PRIMARY KEY,
            kind             TEXT NOT NULL,
            name             TEXT NOT NULL,
            cron_expr        TEXT NOT NULL,
            timezone         TEXT,
            prompt           TEXT NOT NULL,
            status           TEXT NOT NULL,
            target_json      TEXT NOT NULL,
            max_runs         INTEGER,
            run_count        INTEGER NOT NULL DEFAULT 0,
            expires_at       TEXT,
            last_run_at      TEXT,
            next_run_at      TEXT,
            created_by_agent TEXT,
            created_at       TEXT NOT NULL,
            updated_at       TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS schedule_runs (
            run_id       TEXT PRIMARY KEY,
            schedule_id  TEXT NOT NULL REFERENCES schedules(schedule_id) ON DELETE CASCADE,
            agent_id     TEXT,
            workspace_id TEXT,
            status       TEXT NOT NULL,
            summary      TEXT,
            error        TEXT,
            started_at   TEXT NOT NULL,
            finished_at  TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_schedule_runs_sid
            ON schedule_runs(schedule_id, started_at DESC);

        CREATE TABLE IF NOT EXISTS connected_hosts (
            registration_id       TEXT PRIMARY KEY,
            mesh_id               TEXT NOT NULL DEFAULT 'default',
            host_id               TEXT,
            label                 TEXT NOT NULL,
            daemon_pubkey_b64     TEXT NOT NULL,
            direct_endpoints_json TEXT NOT NULL DEFAULT '[]',
            relay_url             TEXT,
            pairing_secret        TEXT NOT NULL DEFAULT '',
            token_id              TEXT,
            cached_hostname       TEXT,
            cached_providers_json TEXT NOT NULL DEFAULT '[]',
            updated_at_ms         INTEGER NOT NULL DEFAULT 0,
            enabled               INTEGER NOT NULL DEFAULT 1,
            created_at            TEXT NOT NULL,
            updated_at            TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS mesh_tombstones (
            mesh_id       TEXT NOT NULL,
            host_id       TEXT NOT NULL,
            deleted_at_ms INTEGER NOT NULL,
            PRIMARY KEY (mesh_id, host_id)
        );

        CREATE TABLE IF NOT EXISTS mesh_tokens (
            token_id              TEXT PRIMARY KEY,
            mesh_id               TEXT NOT NULL,
            peer_host_id          TEXT NOT NULL,
            label                 TEXT NOT NULL DEFAULT '',
            secret                TEXT NOT NULL,
            allowed_host_ids_json TEXT NOT NULL DEFAULT '[]',
            created_at            TEXT NOT NULL,
            expires_at            TEXT,
            revoked_at            TEXT,
            last_used_at          TEXT
        );

        CREATE TABLE IF NOT EXISTS request_receipts (
            scope           TEXT NOT NULL,
            idempotency_key TEXT NOT NULL,
            request_hash    TEXT NOT NULL,
            status          TEXT NOT NULL,
            result_json     TEXT,
            created_at      TEXT NOT NULL,
            PRIMARY KEY (scope, idempotency_key)
        );

        CREATE TABLE IF NOT EXISTS provider_subagents (
            parent_agent_id    TEXT NOT NULL REFERENCES agents(agent_id) ON DELETE CASCADE,
            subagent_id        TEXT NOT NULL,
            parent_subagent_id TEXT,
            title              TEXT NOT NULL,
            subtitle           TEXT,
            model              TEXT,
            status_json        TEXT NOT NULL,
            created_at         TEXT NOT NULL,
            updated_at         TEXT NOT NULL,
            PRIMARY KEY (parent_agent_id, subagent_id)
        );

        CREATE TABLE IF NOT EXISTS provider_subagent_events (
            seq             INTEGER PRIMARY KEY AUTOINCREMENT,
            parent_agent_id TEXT NOT NULL,
            subagent_id     TEXT NOT NULL,
            timestamp       TEXT NOT NULL,
            payload_json    TEXT NOT NULL,
            dedupe_key      TEXT,
            updated_seq     INTEGER
        );

        CREATE INDEX IF NOT EXISTS idx_psub_events
            ON provider_subagent_events(parent_agent_id, subagent_id, seq);
        ",
    )?;
    for (table, col, col_def) in [
        ("provider_subagents", "model", "TEXT"),
        ("provider_subagent_events", "dedupe_key", "TEXT"),
        ("provider_subagent_events", "updated_seq", "INTEGER"),
        (
            "connected_hosts",
            "pairing_secret",
            "TEXT NOT NULL DEFAULT ''",
        ),
        ("connected_hosts", "ssh_alias", "TEXT"),
        ("connected_hosts", "remote_daemon_port", "INTEGER"),
        (
            "connected_hosts",
            "mesh_id",
            "TEXT NOT NULL DEFAULT 'default'",
        ),
        ("connected_hosts", "token_id", "TEXT"),
        ("connected_hosts", "cached_hostname", "TEXT"),
        (
            "connected_hosts",
            "cached_providers_json",
            "TEXT NOT NULL DEFAULT '[]'",
        ),
        (
            "connected_hosts",
            "updated_at_ms",
            "INTEGER NOT NULL DEFAULT 0",
        ),
        ("schedules", "mesh_scope_json", "TEXT"),
        ("finish_subscriptions", "min_settled_seq", "INTEGER"),
    ] {
        cols.ensure_column(conn, table, col, col_def)?;
    }
    conn.execute_batch(
        "
        CREATE UNIQUE INDEX IF NOT EXISTS idx_psub_events_dedupe_uniq
            ON provider_subagent_events(parent_agent_id, subagent_id, dedupe_key)
            WHERE dedupe_key IS NOT NULL;
        CREATE INDEX IF NOT EXISTS idx_psub_events_updated
            ON provider_subagent_events(parent_agent_id, subagent_id, updated_seq);
        CREATE INDEX IF NOT EXISTS idx_psub_events_updated_seq
            ON provider_subagent_events(updated_seq);
        CREATE INDEX IF NOT EXISTS idx_connected_hosts_mesh_host
            ON connected_hosts(mesh_id, host_id);
        CREATE INDEX IF NOT EXISTS idx_mesh_tokens_mesh_peer
            ON mesh_tokens(mesh_id, peer_host_id);
        ",
    )?;
    let cur_ver: i64 = conn
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .unwrap_or(0);
    if cur_ver < 3 {
        conn.execute_batch("PRAGMA user_version = 3;")?;
    }
    Ok(())
}

impl OrbitStore {
    // --- Extended Workspace Operations ---

    pub fn get_workspace(
        &self,
        workspace_id: &str,
    ) -> Result<Option<WorkspaceSummary>, StoreError> {
        let conn = self.read_conn()?;
        let sql = format!(
            "SELECT {} FROM workspaces WHERE workspace_id = ?1",
            crate::WORKSPACE_SELECT_COLS
        );
        conn.query_row(&sql, params![workspace_id], map_workspace_row)
            .optional()
            .map_err(Into::into)
    }

    pub fn list_workspaces_filtered(
        &self,
        include_archived: bool,
        include_background: bool,
    ) -> Result<Vec<WorkspaceSummary>, StoreError> {
        let conn = self.read_conn()?;
        let mut clauses = Vec::new();
        if !include_archived {
            clauses.push("archived_at IS NULL");
        }
        if !include_background {
            clauses.push("background = 0");
        }
        let where_sql = if clauses.is_empty() {
            String::new()
        } else {
            format!("WHERE {}", clauses.join(" AND "))
        };
        let sql = format!(
            "SELECT {} FROM workspaces {where_sql} ORDER BY updated_at DESC",
            crate::WORKSPACE_SELECT_COLS
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map([], map_workspace_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn rename_workspace(&self, workspace_id: &str, title: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE workspaces SET title = ?1, title_locked = 1, is_curated = 1, updated_at = ?2 WHERE workspace_id = ?3",
            params![title, Utc::now().to_rfc3339(), workspace_id],
        )?;
        Ok(())
    }

    pub fn set_workspace_setup_status(
        &self,
        workspace_id: &str,
        status: WorkspaceSetupStatus,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let status_str = serde_json::to_string(&status)?
            .trim_matches('"')
            .to_string();
        conn.execute(
            "UPDATE workspaces SET setup_status = ?1, updated_at = ?2 WHERE workspace_id = ?3",
            params![status_str, Utc::now().to_rfc3339(), workspace_id],
        )?;
        Ok(())
    }

    pub fn archive_workspace_soft(&self, workspace_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let now = Utc::now().to_rfc3339();
        conn.execute(
            "UPDATE workspaces SET archived_at = ?1, updated_at = ?1 WHERE workspace_id = ?2",
            params![now, workspace_id],
        )?;
        Ok(())
    }

    pub fn unarchive_workspace(&self, workspace_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE workspaces SET archived_at = NULL, updated_at = ?1 WHERE workspace_id = ?2",
            params![Utc::now().to_rfc3339(), workspace_id],
        )?;
        Ok(())
    }

    pub fn count_active_workspaces_for_cwd(&self, cwd: &str) -> Result<usize, StoreError> {
        let conn = self.read_conn()?;
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM workspaces WHERE cwd = ?1 AND archived_at IS NULL",
            params![cwd],
            |r| r.get(0),
        )?;
        Ok(count.max(0) as usize)
    }

    // --- Extended Agent Operations ---

    pub fn set_agent_extra_dirs(
        &self,
        agent_id: &str,
        extra_dirs: &[String],
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let json = serde_json::to_string(extra_dirs)?;
        conn.execute(
            "UPDATE agents SET extra_dirs_json = ?1 WHERE agent_id = ?2",
            params![json, agent_id],
        )?;
        Ok(())
    }

    pub fn get_agent_extra_dirs(&self, agent_id: &str) -> Result<Vec<String>, StoreError> {
        let conn = self.read_conn()?;
        let raw: Option<String> = conn
            .query_row(
                "SELECT extra_dirs_json FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(raw
            .as_deref()
            .and_then(|s| serde_json::from_str::<Vec<String>>(s).ok())
            .unwrap_or_default())
    }

    pub fn list_agents_filtered(
        &self,
        workspace_id: Option<&str>,
        include_archived: bool,
        include_background: bool,
        parent_agent_id: Option<&str>,
    ) -> Result<Vec<AgentSummary>, StoreError> {
        let conn = self.read_conn()?;
        let mut clauses: Vec<String> = Vec::new();
        let mut bound: Vec<String> = Vec::new();
        if let Some(ws) = workspace_id {
            bound.push(ws.to_string());
            clauses.push(format!("workspace_id = ?{}", bound.len()));
        }
        if let Some(parent) = parent_agent_id {
            bound.push(parent.to_string());
            clauses.push(format!("parent_agent_id = ?{}", bound.len()));
        }
        if !include_archived {
            clauses.push("archived_at IS NULL".into());
        }
        if !include_background {
            clauses.push("background = 0".into());
        }
        let where_sql = if clauses.is_empty() {
            String::new()
        } else {
            format!("WHERE {}", clauses.join(" AND "))
        };
        let sql = format!(
            "SELECT {} FROM agents {where_sql} ORDER BY updated_at DESC",
            crate::AGENT_SELECT_COLS
        );
        let mut stmt = conn.prepare(&sql)?;
        let params_refs: Vec<&dyn rusqlite::ToSql> =
            bound.iter().map(|s| s as &dyn rusqlite::ToSql).collect();
        let mut rows = stmt
            .query_map(params_refs.as_slice(), map_agent_row)?
            .collect::<Result<Vec<_>, _>>()?;
        if !rows.is_empty() {
            if let Ok(mut grouped) = crate::load_all_queued_prompts_grouped(&conn)
                && !grouped.is_empty()
            {
                for ag in &mut rows {
                    if let Some(items) = grouped.remove(&ag.agent_id) {
                        ag.queued_prompts = items;
                    }
                }
            }
            if let Ok(fg_map) = crate::load_all_foreground_started_at_ms_grouped(&conn) {
                for ag in &mut rows {
                    if ag.status.is_foreground_busy() {
                        ag.foreground_started_at_ms =
                            fg_map.get(&ag.agent_id).copied().or_else(|| {
                                crate::load_foreground_started_at_ms_conn(
                                    &conn,
                                    &ag.agent_id,
                                    &ag.status,
                                )
                            });
                    }
                }
            }
        }
        Ok(rows)
    }

    pub fn list_child_agents(
        &self,
        parent_agent_id: &str,
    ) -> Result<Vec<AgentSummary>, StoreError> {
        self.list_agents_filtered(None, false, true, Some(parent_agent_id))
    }

    pub fn archive_agent_soft(&self, agent_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let now_dt = Utc::now();
        let now = now_dt.to_rfc3339();
        let closed_json = serde_json::to_string(&AgentStatus::Closed)?;
        let row_meta: Option<(String, String, Option<String>)> = conn
            .query_row(
                "SELECT status_json, attention_state, labels_json FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        let (current_status, current_attention, labels_raw) = row_meta
            .map(|(s, a, l)| (Some(s), a, l))
            .unwrap_or_else(|| (None, "none".to_string(), None));
        let normalized_status = match current_status
            .as_deref()
            .and_then(|s| serde_json::from_str::<AgentStatus>(s).ok())
        {
            Some(
                AgentStatus::Running { .. }
                | AgentStatus::Initializing
                | AgentStatus::AutonomousWakeup { .. }
                | AgentStatus::Waiting { .. }
                | AgentStatus::AwaitingPermission { .. },
            ) => closed_json,
            _ => current_status.unwrap_or(closed_json),
        };
        let mut labels: HashMap<String, String> = labels_raw
            .as_deref()
            .and_then(|s| serde_json::from_str(s).ok())
            .unwrap_or_default();
        if current_attention != "none" && !current_attention.trim().is_empty() {
            labels.insert("orbit.pre_archive_attention".to_string(), current_attention);
        } else {
            labels.remove("orbit.pre_archive_attention");
        }
        let next_labels_json = serde_json::to_string(&labels)?;
        conn.execute(
            "UPDATE agents
             SET archived_at = ?1, status_json = ?2, attention_state = 'none', labels_json = ?3, updated_at = ?1
             WHERE agent_id = ?4",
            params![now, normalized_status, next_labels_json, agent_id],
        )?;
        let _ = conn.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
        );
        let _ = crate::sync_turn_lifecycle_for_status_in_tx(
            &conn,
            agent_id,
            &AgentStatus::Closed,
            now_dt.timestamp_millis(),
            0,
            "",
        );
        Ok(())
    }

    pub fn unarchive_agent(&self, agent_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let row_meta: Option<Option<String>> = conn
            .query_row(
                "SELECT labels_json FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        let mut labels: HashMap<String, String> = row_meta
            .flatten()
            .as_deref()
            .and_then(|s| serde_json::from_str(s).ok())
            .unwrap_or_default();
        let restored_attention = labels
            .remove("orbit.pre_archive_attention")
            .filter(|a| !a.trim().is_empty())
            .unwrap_or_else(|| "none".to_string());
        let next_labels_json = serde_json::to_string(&labels)?;
        conn.execute(
            "UPDATE agents SET archived_at = NULL, attention_state = ?1, labels_json = ?2, updated_at = ?3 WHERE agent_id = ?4",
            params![restored_attention, next_labels_json, Utc::now().to_rfc3339(), agent_id],
        )?;
        Ok(())
    }

    pub fn detach_agent(&self, agent_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let labels_raw: Option<String> = conn
            .query_row(
                "SELECT labels_json FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        let mut labels: HashMap<String, String> = labels_raw
            .as_deref()
            .and_then(|s| serde_json::from_str(s).ok())
            .unwrap_or_default();
        labels.retain(|k, _| !k.starts_with("orbit.open_tab."));
        labels.insert(
            orbit_protocol::LABEL_SESSION_TIER.to_string(),
            orbit_protocol::SESSION_TIER_CONVERSATION.to_string(),
        );
        let labels_json = serde_json::to_string(&labels)?;
        conn.execute(
            "UPDATE agents
             SET parent_agent_id = NULL, parent_host_id = NULL, labels_json = ?1, updated_at = ?2
             WHERE agent_id = ?3",
            params![labels_json, Utc::now().to_rfc3339(), agent_id],
        )?;
        Ok(())
    }

    /// Collect all non-archived local descendant `Subagent`s of `root_agent_id` (cycle-safe, max depth 8).
    pub fn list_local_descendant_subagents(
        &self,
        root_agent_id: &str,
    ) -> Result<Vec<AgentSummary>, StoreError> {
        let mut visited = std::collections::HashSet::new();
        visited.insert(root_agent_id.to_string());
        let mut frontier = vec![root_agent_id.to_string()];
        let mut out = Vec::new();
        for _ in 0..8 {
            if frontier.is_empty() {
                break;
            }
            let mut next_frontier = Vec::new();
            for pid in frontier {
                let children = self.list_agents_filtered(None, false, true, Some(&pid))?;
                for child in children {
                    if !visited.insert(child.agent_id.clone()) {
                        continue;
                    }
                    if child.parent_host_id.is_none() && child.is_subagent() {
                        next_frontier.push(child.agent_id.clone());
                        out.push(child);
                    }
                }
            }
            frontier = next_frontier;
        }
        Ok(out)
    }

    pub fn set_agent_attention(
        &self,
        agent_id: &str,
        attention: AttentionState,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let state_str = serde_json::to_string(&attention)?
            .trim_matches('"')
            .to_string();
        conn.execute(
            "UPDATE agents SET attention_state = ?1 WHERE agent_id = ?2",
            params![state_str, agent_id],
        )?;
        Ok(())
    }

    pub fn touch_agent_activity(
        &self,
        agent_id: &str,
        at: DateTime<Utc>,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE agents SET last_activity_at = ?1 WHERE agent_id = ?2",
            params![at.to_rfc3339(), agent_id],
        )?;
        Ok(())
    }

    pub fn update_agent_status(
        &self,
        agent_id: &str,
        status: &AgentStatus,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now = Utc::now();
        let status_json = serde_json::to_string(status)?;
        tx.execute(
            "UPDATE agents SET status_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
            params![status_json, now.to_rfc3339(), agent_id],
        )?;
        crate::sync_turn_lifecycle_for_status_in_tx(
            &tx,
            agent_id,
            status,
            now.timestamp_millis(),
            0,
            "",
        )?;
        tx.commit()?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_agent_fields(
        &self,
        agent_id: &str,
        title: Option<&str>,
        model: Option<Option<&str>>,
        effort: Option<Option<ReasoningEffort>>,
        mode: Option<&SessionMode>,
        labels: Option<&HashMap<String, String>>,
        handle: Option<&str>,
        task_summary: Option<&str>,
        fast_mode: Option<bool>,
    ) -> Result<(), StoreError> {
        use rusqlite::types::Value as SqlValue;

        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        let mut set_clauses: Vec<String> = Vec::new();
        let mut bind_vals: Vec<SqlValue> = Vec::new();
        let mut push_field = |col: &'static str, val: SqlValue| {
            bind_vals.push(val);
            set_clauses.push(format!("{col} = ?{}", bind_vals.len()));
        };

        if let Some(t) = title {
            push_field("title", SqlValue::Text(t.to_string()));
        }
        if let Some(m) = model {
            push_field(
                "model",
                match m {
                    Some(s) => SqlValue::Text(s.to_string()),
                    None => SqlValue::Null,
                },
            );
        }
        if let Some(e) = effort {
            let eff_val = match e {
                Some(eff) => SqlValue::Text(serde_json::to_string(&eff)?),
                None => SqlValue::Null,
            };
            push_field("effort_json", eff_val);
        }
        if let Some(md) = mode {
            push_field("mode_json", SqlValue::Text(serde_json::to_string(md)?));
        }
        if labels.is_some() || handle.is_some() {
            let existing_row: Option<(Option<String>, String)> = tx
                .query_row(
                    "SELECT handle, labels_json FROM agents WHERE agent_id = ?1",
                    params![agent_id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            let Some((existing_handle, raw_json)) = existing_row else {
                tx.commit()?;
                return Ok(());
            };
            let mut merged: HashMap<String, String> =
                serde_json::from_str(&raw_json).unwrap_or_default();
            let mut labels_dirty = false;

            if let Some(lbls) = labels {
                for (k, v) in lbls {
                    if v.is_empty() {
                        merged.remove(k);
                    } else {
                        merged.insert(k.clone(), v.clone());
                    }
                }
                labels_dirty = true;
            }
            if let Some(h) = handle {
                let trimmed = h.trim();
                if !trimmed.is_empty()
                    && let Some(old) = existing_handle.as_deref()
                    && !old.trim().is_empty()
                    && !old.trim().eq_ignore_ascii_case(trimmed)
                {
                    crate::workspace_sync::record_previous_handle_alias(&mut merged, old, trimmed);
                    labels_dirty = true;
                }
                push_field(
                    "handle",
                    if trimmed.is_empty() {
                        SqlValue::Null
                    } else {
                        SqlValue::Text(trimmed.to_string())
                    },
                );
            }
            if labels_dirty {
                push_field(
                    "labels_json",
                    SqlValue::Text(serde_json::to_string(&merged)?),
                );
            }
        }
        if let Some(ts) = task_summary {
            let trimmed = ts.trim();
            push_field(
                "task_summary",
                if trimmed.is_empty() {
                    SqlValue::Null
                } else {
                    SqlValue::Text(trimmed.to_string())
                },
            );
        }
        if let Some(fm) = fast_mode {
            push_field("fast_mode", SqlValue::Integer(i64::from(fm)));
        }

        if set_clauses.is_empty() {
            tx.commit()?;
            return Ok(());
        }

        let mut ts_fields: Vec<&str> = Vec::new();
        if model.is_some() {
            ts_fields.push("model");
        }
        if effort.is_some() {
            ts_fields.push("effort");
        }
        if mode.is_some() {
            ts_fields.push("mode");
        }
        if fast_mode.is_some() {
            ts_fields.push("fast_mode");
        }
        let now_str = if ts_fields.is_empty() {
            Utc::now().to_rfc3339()
        } else {
            Self::next_monotonic_field_timestamp_tx(&tx, agent_id, &ts_fields)?
        };
        bind_vals.push(SqlValue::Text(now_str.clone()));
        set_clauses.push(format!("updated_at = ?{}", bind_vals.len()));
        bind_vals.push(SqlValue::Text(agent_id.to_string()));
        let sql = format!(
            "UPDATE agents SET {} WHERE agent_id = ?{}",
            set_clauses.join(", "),
            bind_vals.len()
        );
        tx.execute(&sql, rusqlite::params_from_iter(bind_vals))?;
        if model.is_some() || effort.is_some() || mode.is_some() || fast_mode.is_some() {
            let ver = Self::allocate_next_field_version_tx(&tx)?;
            if model.is_some() {
                Self::advance_agent_field_version_tx(&tx, agent_id, "model", ver, &now_str, "")?;
            }
            if effort.is_some() {
                Self::advance_agent_field_version_tx(&tx, agent_id, "effort", ver, &now_str, "")?;
            }
            if mode.is_some() {
                Self::advance_agent_field_version_tx(&tx, agent_id, "mode", ver, &now_str, "")?;
            }
            if fast_mode.is_some() {
                Self::advance_agent_field_version_tx(
                    &tx,
                    agent_id,
                    "fast_mode",
                    ver,
                    &now_str,
                    "",
                )?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    /// Return the most recent assistant message text for finish-notification summaries without loading a provider.
    pub fn last_assistant_message_text(
        &self,
        agent_id: &str,
    ) -> Result<Option<String>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'assistant_message'
             ORDER BY seq DESC LIMIT 1",
        )?;
        let raw: Option<String> = stmt.query_row(params![agent_id], |r| r.get(0)).optional()?;
        if let Some(json) = raw
            && let Ok(TimelinePayload::AssistantMessage { text, .. }) =
                serde_json::from_str::<TimelinePayload>(&json)
        {
            return Ok(Some(text));
        }
        Ok(None)
    }

    // --- Finish Subscriptions ---

    pub fn upsert_finish_subscription(
        &self,
        sub: &StoredFinishSubscription,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let normalized_host = sub
            .target_host_id
            .as_deref()
            .map(str::trim)
            .filter(|h| !h.is_empty());
        // Atomically replace any existing subscription(s) for the same
        // `(caller_agent_id, child_agent_id, target_host_id)` so repeated `register()` calls
        // (which mint a fresh `id`) can never orphan stale rows in SQLite.
        match normalized_host {
            Some(host_id) => {
                tx.execute(
                    "DELETE FROM finish_subscriptions
                     WHERE caller_agent_id = ?1 AND child_agent_id = ?2 AND target_host_id = ?3
                       AND id <> ?4",
                    params![sub.caller_agent_id, sub.child_agent_id, host_id, sub.id],
                )?;
            }
            None => {
                tx.execute(
                    "DELETE FROM finish_subscriptions
                     WHERE caller_agent_id = ?1 AND child_agent_id = ?2
                       AND (target_host_id IS NULL OR TRIM(target_host_id) = '')
                       AND id <> ?3",
                    params![sub.caller_agent_id, sub.child_agent_id, sub.id],
                )?;
            }
        }
        let perms_json = serde_json::to_string(&sub.delivered_perm_ids)?;
        let min_settled_seq_i64 = sub.min_settled_seq.and_then(|s| i64::try_from(s).ok());
        tx.execute(
            "INSERT INTO finish_subscriptions (
                id, caller_agent_id, child_agent_id, target_host_id,
                require_parent_owner, delivered_perm_ids_json, created_at, min_settled_seq
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(id) DO UPDATE SET
                caller_agent_id = excluded.caller_agent_id,
                child_agent_id = excluded.child_agent_id,
                target_host_id = excluded.target_host_id,
                require_parent_owner = excluded.require_parent_owner,
                delivered_perm_ids_json = excluded.delivered_perm_ids_json,
                created_at = excluded.created_at,
                min_settled_seq = excluded.min_settled_seq",
            params![
                sub.id,
                sub.caller_agent_id,
                sub.child_agent_id,
                normalized_host,
                i32::from(sub.require_parent_owner),
                perms_json,
                sub.created_at.to_rfc3339(),
                min_settled_seq_i64,
            ],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn list_finish_subscriptions(&self) -> Result<Vec<StoredFinishSubscription>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT id, caller_agent_id, child_agent_id, target_host_id,
                    require_parent_owner, delivered_perm_ids_json, created_at, min_settled_seq
             FROM finish_subscriptions ORDER BY created_at ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            let perms_str: String = row.get(5)?;
            let ts: String = row.get(6)?;
            let min_settled_seq = row
                .get::<_, Option<i64>>(7)?
                .and_then(|n| u64::try_from(n).ok());
            Ok(StoredFinishSubscription {
                id: row.get(0)?,
                caller_agent_id: row.get(1)?,
                child_agent_id: row.get(2)?,
                target_host_id: row.get(3)?,
                require_parent_owner: row.get::<_, i32>(4)? != 0,
                delivered_perm_ids: serde_json::from_str(&perms_str).unwrap_or_default(),
                created_at: parse_ts(&ts),
                min_settled_seq,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn list_finish_subscriptions_for_caller(
        &self,
        caller_agent_id: &str,
    ) -> Result<Vec<StoredFinishSubscription>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT id, caller_agent_id, child_agent_id, target_host_id,
                    require_parent_owner, delivered_perm_ids_json, created_at, min_settled_seq
             FROM finish_subscriptions
             WHERE caller_agent_id = ?1
             ORDER BY created_at ASC",
        )?;
        let rows = stmt.query_map(params![caller_agent_id], |row| {
            let perms_str: String = row.get(5)?;
            let ts: String = row.get(6)?;
            let min_settled_seq = row
                .get::<_, Option<i64>>(7)?
                .and_then(|n| u64::try_from(n).ok());
            Ok(StoredFinishSubscription {
                id: row.get(0)?,
                caller_agent_id: row.get(1)?,
                child_agent_id: row.get(2)?,
                target_host_id: row.get(3)?,
                require_parent_owner: row.get::<_, i32>(4)? != 0,
                delivered_perm_ids: serde_json::from_str(&perms_str).unwrap_or_default(),
                created_at: parse_ts(&ts),
                min_settled_seq,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn mark_finish_subscription_perm_delivered(
        &self,
        sub_id: &str,
        perm_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let raw: Option<String> = conn
            .query_row(
                "SELECT delivered_perm_ids_json FROM finish_subscriptions WHERE id = ?1",
                params![sub_id],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(s) = raw {
            let mut ids: Vec<String> = serde_json::from_str(&s).unwrap_or_default();
            if !ids.iter().any(|x| x == perm_id) {
                ids.push(perm_id.to_string());
                let json = serde_json::to_string(&ids)?;
                conn.execute(
                    "UPDATE finish_subscriptions SET delivered_perm_ids_json = ?1 WHERE id = ?2",
                    params![json, sub_id],
                )?;
            }
        }
        Ok(())
    }

    pub fn delete_finish_subscription(&self, id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM finish_subscriptions WHERE id = ?1",
            params![id],
        )?;
        Ok(())
    }

    pub fn delete_finish_subscriptions_for_caller(
        &self,
        caller_agent_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM finish_subscriptions WHERE caller_agent_id = ?1",
            params![caller_agent_id],
        )?;
        Ok(())
    }

    pub fn delete_finish_subscription_for_pair(
        &self,
        caller_agent_id: &str,
        child_agent_id: &str,
        target_host_id: Option<&str>,
    ) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let removed = match target_host_id.filter(|h| !h.trim().is_empty()) {
            Some(host_id) => conn.execute(
                "DELETE FROM finish_subscriptions
                 WHERE caller_agent_id = ?1 AND child_agent_id = ?2 AND target_host_id = ?3",
                params![caller_agent_id, child_agent_id, host_id],
            )?,
            None => conn.execute(
                "DELETE FROM finish_subscriptions
                 WHERE caller_agent_id = ?1 AND child_agent_id = ?2 AND target_host_id IS NULL",
                params![caller_agent_id, child_agent_id],
            )?,
        };
        Ok(removed)
    }

    pub fn has_finish_subscriptions_for_caller(
        &self,
        caller_agent_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM finish_subscriptions WHERE caller_agent_id = ?1",
            params![caller_agent_id],
            |r| r.get(0),
        )?;
        Ok(count > 0)
    }

    // --- Agent Profiles ---

    pub fn upsert_profile(&self, profile: &AgentProfile) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let provider_json = serde_json::to_string(&profile.provider)?;
        let effort_json = profile
            .effort
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        let mode_json = serde_json::to_string(&profile.mode)?;
        let mcp_policy_json = serde_json::to_string(&profile.mcp_policy)?;
        conn.execute(
            "INSERT INTO agent_profiles (
                profile_id, name, provider_json, model, effort_json, mode_json,
                when_to_use, system_prompt_append, mcp_policy_json, created_at, updated_at,
                fast_mode, acp_agent_id
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
             ON CONFLICT(profile_id) DO UPDATE SET
                name = excluded.name,
                provider_json = excluded.provider_json,
                model = excluded.model,
                effort_json = excluded.effort_json,
                mode_json = excluded.mode_json,
                when_to_use = excluded.when_to_use,
                system_prompt_append = excluded.system_prompt_append,
                mcp_policy_json = excluded.mcp_policy_json,
                updated_at = excluded.updated_at,
                fast_mode = excluded.fast_mode,
                acp_agent_id = excluded.acp_agent_id",
            params![
                profile.profile_id,
                profile.name,
                provider_json,
                profile.model,
                effort_json,
                mode_json,
                profile.when_to_use,
                profile.system_prompt_append,
                mcp_policy_json,
                profile.created_at.to_rfc3339(),
                profile.updated_at.to_rfc3339(),
                i32::from(profile.fast_mode),
                profile.acp_agent_id,
            ],
        )?;
        Ok(())
    }

    pub fn list_profiles(&self) -> Result<Vec<AgentProfile>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT profile_id, name, provider_json, model, effort_json, mode_json,
                    when_to_use, system_prompt_append, mcp_policy_json, created_at, updated_at,
                    fast_mode, acp_agent_id
             FROM agent_profiles ORDER BY name COLLATE NOCASE ASC",
        )?;
        let rows = stmt.query_map([], map_profile_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn get_profile(&self, profile_id: &str) -> Result<Option<AgentProfile>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT profile_id, name, provider_json, model, effort_json, mode_json,
                    when_to_use, system_prompt_append, mcp_policy_json, created_at, updated_at,
                    fast_mode, acp_agent_id
             FROM agent_profiles WHERE profile_id = ?1",
            params![profile_id],
            map_profile_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn get_profile_by_name(&self, name: &str) -> Result<Option<AgentProfile>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT profile_id, name, provider_json, model, effort_json, mode_json,
                    when_to_use, system_prompt_append, mcp_policy_json, created_at, updated_at,
                    fast_mode, acp_agent_id
             FROM agent_profiles WHERE LOWER(name) = LOWER(?1)",
            params![name],
            map_profile_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn delete_profile(&self, profile_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM agent_profiles WHERE profile_id = ?1",
            params![profile_id],
        )?;
        Ok(())
    }

    // --- Schedules & Heartbeats ---

    pub fn upsert_schedule(&self, sched: &ScheduleSpec) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let kind_str = match sched.kind {
            ScheduleKind::Schedule => "schedule",
            ScheduleKind::Heartbeat => "heartbeat",
        };
        let status_str = match sched.status {
            ScheduleStatus::Active => "active",
            ScheduleStatus::Paused => "paused",
            ScheduleStatus::Completed => "completed",
        };
        let target_json = serde_json::to_string(&sched.target)?;
        let mesh_scope_json = sched
            .mesh_scope
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        conn.execute(
            "INSERT INTO schedules (
                schedule_id, kind, name, cron_expr, timezone, prompt, status, target_json,
                max_runs, run_count, expires_at, last_run_at, next_run_at,
                created_by_agent, created_at, updated_at, mesh_scope_json
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)
             ON CONFLICT(schedule_id) DO UPDATE SET
                name = excluded.name,
                cron_expr = excluded.cron_expr,
                timezone = excluded.timezone,
                prompt = excluded.prompt,
                status = excluded.status,
                target_json = excluded.target_json,
                max_runs = excluded.max_runs,
                run_count = excluded.run_count,
                expires_at = excluded.expires_at,
                last_run_at = excluded.last_run_at,
                next_run_at = excluded.next_run_at,
                updated_at = excluded.updated_at,
                mesh_scope_json = COALESCE(excluded.mesh_scope_json, schedules.mesh_scope_json)",
            params![
                sched.schedule_id,
                kind_str,
                sched.name,
                sched.cron_expr,
                sched.timezone,
                sched.prompt,
                status_str,
                target_json,
                sched.max_runs.map(i64::from),
                i64::from(sched.run_count),
                sched.expires_at.map(|t| t.to_rfc3339()),
                sched.last_run_at.map(|t| t.to_rfc3339()),
                sched.next_run_at.map(|t| t.to_rfc3339()),
                sched.created_by_agent,
                sched.created_at.to_rfc3339(),
                sched.updated_at.to_rfc3339(),
                mesh_scope_json,
            ],
        )?;
        Ok(())
    }

    pub fn get_schedule(&self, schedule_id: &str) -> Result<Option<ScheduleSpec>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT schedule_id, kind, name, cron_expr, timezone, prompt, status, target_json,
                    max_runs, run_count, expires_at, last_run_at, next_run_at,
                    created_by_agent, created_at, updated_at, mesh_scope_json
             FROM schedules WHERE schedule_id = ?1",
            params![schedule_id],
            map_schedule_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_schedules(&self, include_completed: bool) -> Result<Vec<ScheduleSpec>, StoreError> {
        let conn = self.read_conn()?;
        let sql = if include_completed {
            "SELECT schedule_id, kind, name, cron_expr, timezone, prompt, status, target_json,
                    max_runs, run_count, expires_at, last_run_at, next_run_at,
                    created_by_agent, created_at, updated_at, mesh_scope_json
             FROM schedules ORDER BY created_at DESC"
        } else {
            "SELECT schedule_id, kind, name, cron_expr, timezone, prompt, status, target_json,
                    max_runs, run_count, expires_at, last_run_at, next_run_at,
                    created_by_agent, created_at, updated_at, mesh_scope_json
             FROM schedules WHERE status != 'completed' ORDER BY created_at DESC"
        };
        let mut stmt = conn.prepare(sql)?;
        let rows = stmt.query_map([], map_schedule_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn delete_schedule(&self, schedule_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM schedules WHERE schedule_id = ?1",
            params![schedule_id],
        )?;
        Ok(())
    }

    pub fn delete_heartbeats_for_agent(&self, agent_id: &str) -> Result<Vec<String>, StoreError> {
        let all = self.list_schedules(true)?;
        let mut removed = Vec::new();
        for s in all {
            if s.kind == ScheduleKind::Heartbeat
                && matches!(&s.target, ScheduleTarget::ExistingAgent { agent_id: aid } if aid == agent_id)
            {
                self.delete_schedule(&s.schedule_id)?;
                removed.push(s.schedule_id);
            }
        }
        Ok(removed)
    }

    pub fn has_active_heartbeats_for_agent(&self, agent_id: &str) -> Result<bool, StoreError> {
        let active = self.list_schedules(false)?;
        Ok(active.iter().any(|s| {
            s.kind == ScheduleKind::Heartbeat
                && s.status == ScheduleStatus::Active
                && matches!(&s.target, ScheduleTarget::ExistingAgent { agent_id: aid } if aid == agent_id)
        }))
    }

    pub fn insert_schedule_run(&self, run: &ScheduleRunRecord) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let status_str = schedule_run_status_str(run.status);
        conn.execute(
            "INSERT INTO schedule_runs (
                run_id, schedule_id, agent_id, workspace_id, status,
                summary, error, started_at, finished_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            params![
                run.run_id,
                run.schedule_id,
                run.agent_id,
                run.workspace_id,
                status_str,
                run.summary,
                run.error,
                run.started_at.to_rfc3339(),
                run.finished_at.map(|t| t.to_rfc3339()),
            ],
        )?;
        Ok(())
    }

    pub fn finish_schedule_run(
        &self,
        run_id: &str,
        status: ScheduleRunStatus,
        agent_id: Option<&str>,
        workspace_id: Option<&str>,
        summary: Option<&str>,
        error: Option<&str>,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let status_str = schedule_run_status_str(status);
        conn.execute(
            "UPDATE schedule_runs
             SET status = ?1,
                 agent_id = COALESCE(?2, agent_id),
                 workspace_id = COALESCE(?3, workspace_id),
                 summary = COALESCE(?4, summary),
                 error = COALESCE(?5, error),
                 finished_at = ?6
             WHERE run_id = ?7",
            params![
                status_str,
                agent_id,
                workspace_id,
                summary,
                error,
                Utc::now().to_rfc3339(),
                run_id,
            ],
        )?;
        Ok(())
    }

    pub fn list_schedule_runs(
        &self,
        schedule_id: &str,
        limit: usize,
    ) -> Result<Vec<ScheduleRunRecord>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT run_id, schedule_id, agent_id, workspace_id, status,
                    summary, error, started_at, finished_at
             FROM schedule_runs
             WHERE schedule_id = ?1
             ORDER BY started_at DESC
             LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![schedule_id, limit as i64], |row| {
            let status_s: String = row.get(4)?;
            let started_s: String = row.get(7)?;
            let finished_opt: Option<String> = row.get(8)?;
            Ok(ScheduleRunRecord {
                run_id: row.get(0)?,
                schedule_id: row.get(1)?,
                agent_id: row.get(2)?,
                workspace_id: row.get(3)?,
                status: parse_schedule_run_status(&status_s),
                summary: row.get(5)?,
                error: row.get(6)?,
                started_at: parse_ts(&started_s),
                finished_at: finished_opt.as_deref().map(parse_ts),
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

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
        let mut stmt = conn.prepare(
            "SELECT registration_id, host_id, label, daemon_pubkey_b64,
                    direct_endpoints_json, relay_url, enabled, created_at, updated_at, pairing_secret,
                    ssh_alias, remote_daemon_port, mesh_id, token_id, cached_hostname,
                    cached_providers_json, updated_at_ms
             FROM connected_hosts ORDER BY created_at ASC",
        )?;
        let rows = stmt.query_map([], map_connected_host_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn list_connected_hosts_for_mesh(
        &self,
        mesh_id: &str,
    ) -> Result<Vec<StoredConnectedHost>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT registration_id, host_id, label, daemon_pubkey_b64,
                    direct_endpoints_json, relay_url, enabled, created_at, updated_at, pairing_secret,
                    ssh_alias, remote_daemon_port, mesh_id, token_id, cached_hostname,
                    cached_providers_json, updated_at_ms
             FROM connected_hosts WHERE mesh_id = ?1 ORDER BY created_at ASC",
        )?;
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
            "SELECT registration_id, host_id, label, daemon_pubkey_b64,
                    direct_endpoints_json, relay_url, enabled, created_at, updated_at, pairing_secret,
                    ssh_alias, remote_daemon_port, mesh_id, token_id, cached_hostname,
                    cached_providers_json, updated_at_ms
             FROM connected_hosts WHERE registration_id = ?1",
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
            "SELECT registration_id, host_id, label, daemon_pubkey_b64,
                    direct_endpoints_json, relay_url, enabled, created_at, updated_at, pairing_secret,
                    ssh_alias, remote_daemon_port, mesh_id, token_id, cached_hostname,
                    cached_providers_json, updated_at_ms
             FROM connected_hosts WHERE host_id = ?1 LIMIT 1",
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
            "SELECT registration_id, host_id, label, daemon_pubkey_b64,
                    direct_endpoints_json, relay_url, enabled, created_at, updated_at, pairing_secret,
                    ssh_alias, remote_daemon_port, mesh_id, token_id, cached_hostname,
                    cached_providers_json, updated_at_ms
             FROM connected_hosts WHERE mesh_id = ?1 AND host_id = ?2 LIMIT 1",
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
            let mut stmt = conn.prepare(
                "SELECT token_id, mesh_id, peer_host_id, label, secret, allowed_host_ids_json,
                        created_at, expires_at, revoked_at, last_used_at
                 FROM mesh_tokens WHERE mesh_id = ?1 ORDER BY created_at DESC",
            )?;
            let rows = stmt.query_map(params![mid], map_mesh_token_row)?;
            rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
        } else {
            let mut stmt = conn.prepare(
                "SELECT token_id, mesh_id, peer_host_id, label, secret, allowed_host_ids_json,
                        created_at, expires_at, revoked_at, last_used_at
                 FROM mesh_tokens ORDER BY created_at DESC",
            )?;
            let rows = stmt.query_map([], map_mesh_token_row)?;
            rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
        }
    }

    pub fn list_active_mesh_tokens(
        &self,
        now: DateTime<Utc>,
    ) -> Result<Vec<StoredMeshToken>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT token_id, mesh_id, peer_host_id, label, secret, allowed_host_ids_json,
                    created_at, expires_at, revoked_at, last_used_at
             FROM mesh_tokens WHERE revoked_at IS NULL ORDER BY created_at DESC",
        )?;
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

    pub fn is_mesh_token_active(
        &self,
        token_id: &str,
        secret: &str,
        now: DateTime<Utc>,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let row: Option<StoredMeshToken> = conn
            .query_row(
                "SELECT token_id, mesh_id, peer_host_id, label, secret, allowed_host_ids_json,
                        created_at, expires_at, revoked_at, last_used_at
                 FROM mesh_tokens WHERE token_id = ?1",
                params![token_id],
                map_mesh_token_row,
            )
            .optional()?;
        Ok(row.is_some_and(|tok| {
            tok.is_active_at(now)
                && orbit_crypto::constant_time_eq(tok.secret.as_bytes(), secret.as_bytes())
        }))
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

    // --- Idempotency Receipts ---

    pub fn check_or_reserve_receipt(
        &self,
        scope: &str,
        key: &str,
        request_hash: &str,
    ) -> Result<ReceiptOutcome, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let existing: Option<(String, String, Option<String>)> = tx
            .query_row(
                "SELECT request_hash, status, result_json
                 FROM request_receipts WHERE scope = ?1 AND idempotency_key = ?2",
                params![scope, key],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        if let Some((saved_hash, status, result_json)) = existing {
            if saved_hash != request_hash {
                return Ok(ReceiptOutcome::Conflict);
            }
            if status == "committed"
                && let Some(res) = result_json
            {
                return Ok(ReceiptOutcome::Committed(res));
            }
            return Ok(ReceiptOutcome::PendingInFlight);
        }
        tx.execute(
            "INSERT INTO request_receipts (scope, idempotency_key, request_hash, status, result_json, created_at)
             VALUES (?1, ?2, ?3, 'pending', NULL, ?4)",
            params![scope, key, request_hash, Utc::now().to_rfc3339()],
        )?;
        tx.commit()?;
        Ok(ReceiptOutcome::Reserved)
    }

    pub fn commit_receipt(
        &self,
        scope: &str,
        key: &str,
        result_json: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE request_receipts SET status = 'committed', result_json = ?1
             WHERE scope = ?2 AND idempotency_key = ?3",
            params![result_json, scope, key],
        )?;
        Ok(())
    }

    pub fn delete_pending_receipt(&self, scope: &str, key: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM request_receipts
             WHERE scope = ?1 AND idempotency_key = ?2 AND status = 'pending'",
            params![scope, key],
        )?;
        Ok(())
    }

    // --- Provider-Native Subagents ---

    pub fn upsert_provider_subagent(
        &self,
        desc: &ProviderSubagentDescriptor,
    ) -> Result<(), StoreError> {
        let _ = self.upsert_provider_subagent_inner(desc, None)?;
        Ok(())
    }

    /// Atomically upserts a provider subagent descriptor AND advances
    /// `pending_turn_replay_checkpoints` in ONE SQLite transaction (R11-04).
    /// Returns `Ok(false)` when `spill_index` was already committed earlier.
    #[allow(clippy::too_many_arguments)]
    pub fn upsert_provider_subagent_with_replay_checkpoint(
        &self,
        desc: &ProviderSubagentDescriptor,
        agent_id: &str,
        message_id: &str,
        checkpoint_turn_id: &str,
        spill_index: u64,
        next_byte_offset: u64,
    ) -> Result<bool, StoreError> {
        self.upsert_provider_subagent_inner(
            desc,
            Some((
                agent_id,
                message_id,
                checkpoint_turn_id,
                spill_index,
                next_byte_offset,
            )),
        )
    }

    fn upsert_provider_subagent_inner(
        &self,
        desc: &ProviderSubagentDescriptor,
        replay_cp: Option<(&str, &str, &str, u64, u64)>,
    ) -> Result<bool, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if let Some((cp_agent_id, cp_msg_id, _, spill_index, _)) = replay_cp
            && Self::replay_checkpoint_already_committed_in_tx(
                &tx,
                cp_agent_id,
                cp_msg_id,
                spill_index,
            )?
        {
            tx.commit()?;
            return Ok(false);
        }
        let status_json = serde_json::to_string(&desc.status)?;
        tx.execute(
            "INSERT INTO provider_subagents (
                parent_agent_id, subagent_id, parent_subagent_id, title, subtitle, model,
                status_json, created_at, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
             ON CONFLICT(parent_agent_id, subagent_id) DO UPDATE SET
                parent_subagent_id = COALESCE(excluded.parent_subagent_id, provider_subagents.parent_subagent_id),
                title = CASE
                    WHEN excluded.title = excluded.subagent_id
                         AND length(trim(provider_subagents.title)) > 0
                    THEN provider_subagents.title
                    ELSE excluded.title
                END,
                subtitle = COALESCE(excluded.subtitle, provider_subagents.subtitle),
                model = COALESCE(excluded.model, provider_subagents.model),
                status_json = excluded.status_json,
                updated_at = excluded.updated_at",
            params![
                desc.parent_agent_id,
                desc.subagent_id,
                desc.parent_subagent_id,
                desc.title,
                desc.subtitle,
                desc.model,
                status_json,
                desc.created_at.to_rfc3339(),
                desc.updated_at.to_rfc3339(),
            ],
        )?;
        if let Some((cp_agent_id, msg_id, cp_tid, spill_index, next_byte_offset)) = replay_cp {
            Self::upsert_replay_checkpoint_in_tx(
                &tx,
                cp_agent_id,
                Some((msg_id, cp_tid, spill_index, next_byte_offset)),
            )?;
        }
        tx.commit()?;
        Ok(true)
    }

    pub fn list_provider_subagents(
        &self,
        parent_agent_id: &str,
    ) -> Result<Vec<ProviderSubagentDescriptor>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT parent_agent_id, subagent_id, parent_subagent_id, title, subtitle, model,
                    status_json, created_at, updated_at
             FROM provider_subagents
             WHERE parent_agent_id = ?1
             ORDER BY created_at ASC",
        )?;
        let rows = stmt.query_map(params![parent_agent_id], |row| {
            let status_str: String = row.get(6)?;
            let created_s: String = row.get(7)?;
            let updated_s: String = row.get(8)?;
            Ok(ProviderSubagentDescriptor {
                parent_agent_id: row.get(0)?,
                subagent_id: row.get(1)?,
                parent_subagent_id: row.get(2)?,
                title: row.get(3)?,
                subtitle: row.get(4)?,
                model: row.get(5)?,
                status: serde_json::from_str(&status_str)
                    .unwrap_or(ProviderSubagentStatus::Running),
                created_at: parse_ts(&created_s),
                updated_at: parse_ts(&updated_s),
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    /// Settle all `ProviderSubagentStatus::Running` rows belonging to `parent_agent_id` into
    /// `terminal_status` (`Completed` / `Failed` / `Canceled`), updating `updated_at` and
    /// returning the updated descriptors for live broadcast and conditional-timer wakeup.
    pub fn settle_running_provider_subagents_for_agent(
        &self,
        parent_agent_id: &str,
        terminal_status: ProviderSubagentStatus,
    ) -> Result<Vec<ProviderSubagentDescriptor>, StoreError> {
        if terminal_status == ProviderSubagentStatus::Running {
            return Ok(Vec::new());
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let running_rows: Vec<ProviderSubagentDescriptor> = {
            let mut stmt = tx.prepare(
                "SELECT parent_agent_id, subagent_id, parent_subagent_id, title, subtitle, model,
                        status_json, created_at, updated_at
                 FROM provider_subagents
                 WHERE parent_agent_id = ?1
                 ORDER BY created_at ASC",
            )?;
            let rows = stmt.query_map(params![parent_agent_id], |row| {
                let status_str: String = row.get(6)?;
                let created_s: String = row.get(7)?;
                let updated_s: String = row.get(8)?;
                Ok(ProviderSubagentDescriptor {
                    parent_agent_id: row.get(0)?,
                    subagent_id: row.get(1)?,
                    parent_subagent_id: row.get(2)?,
                    title: row.get(3)?,
                    subtitle: row.get(4)?,
                    model: row.get(5)?,
                    status: serde_json::from_str(&status_str)
                        .unwrap_or(ProviderSubagentStatus::Running),
                    created_at: parse_ts(&created_s),
                    updated_at: parse_ts(&updated_s),
                })
            })?;
            let all = rows.collect::<Result<Vec<_>, _>>()?;
            all.into_iter()
                .filter(|d| d.status == ProviderSubagentStatus::Running)
                .collect()
        };
        if running_rows.is_empty() {
            return Ok(Vec::new());
        }
        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let term_json = serde_json::to_string(&terminal_status)?;
        let running_json = serde_json::to_string(&ProviderSubagentStatus::Running)?;
        let mut settled = Vec::with_capacity(running_rows.len());
        for mut desc in running_rows {
            let updated = tx.execute(
                "UPDATE provider_subagents
                 SET status_json = ?1, updated_at = ?2
                 WHERE parent_agent_id = ?3
                   AND subagent_id = ?4
                   AND (status_json = ?5 OR status_json NOT IN ('\"completed\"', '\"failed\"', '\"canceled\"'))",
                params![
                    &term_json,
                    &now_str,
                    &desc.parent_agent_id,
                    &desc.subagent_id,
                    &running_json,
                ],
            )?;
            if updated > 0 {
                desc.status = terminal_status;
                desc.updated_at = now;
                settled.push(desc);
            }
        }
        tx.commit()?;
        Ok(settled)
    }

    /// Reconcile historical `provider_subagents` rows stuck in `Running` whose
    /// parent timeline shows the corresponding `ToolCall(Subagent)` launch call
    /// ended in `Failed` and no subagent timeline events were ever recorded.
    ///
    /// Returns the number of rows transitioned from `Running` to `Failed`.
    pub fn reconcile_failed_launch_provider_subagents(&self) -> Result<usize, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let running_json = serde_json::to_string(&ProviderSubagentStatus::Running)?;
        let failed_json = serde_json::to_string(&ProviderSubagentStatus::Failed)?;

        let candidates: Vec<(String, String)> = {
            let mut stmt = tx.prepare(
                "SELECT ps.parent_agent_id, ps.subagent_id
                 FROM provider_subagents ps
                 WHERE ps.status_json = ?1
                   AND NOT EXISTS (
                       SELECT 1 FROM provider_subagent_events e
                       WHERE e.parent_agent_id = ps.parent_agent_id
                         AND e.subagent_id = ps.subagent_id
                   )",
            )?;
            let rows = stmt.query_map(params![&running_json], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            })?;
            rows.collect::<Result<Vec<_>, _>>()?
        };

        if candidates.is_empty() {
            return Ok(0);
        }

        let mut by_parent: HashMap<String, Vec<String>> = HashMap::new();
        for (parent_id, subagent_id) in candidates {
            by_parent.entry(parent_id).or_default().push(subagent_id);
        }

        let now_str = Utc::now().to_rfc3339();
        let mut healed = 0usize;

        for (parent_id, subagent_ids) in by_parent {
            let mut latest_launch_status: HashMap<String, ToolCallStatus> = HashMap::new();
            {
                let mut stmt = tx.prepare(
                    "SELECT payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND payload_json LIKE '%\"kind\":\"subagent\"%'
                     ORDER BY seq ASC",
                )?;
                let mut rows = stmt.query(params![&parent_id])?;
                while let Some(row) = rows.next()? {
                    let payload_json: String = row.get(0)?;
                    if let Ok(TimelinePayload::ToolCall {
                        status,
                        detail:
                            ToolCallDetail::Subagent {
                                child_agent_id: Some(child_id),
                                ..
                            },
                        ..
                    }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                        && !child_id.is_empty()
                    {
                        latest_launch_status.insert(child_id, status);
                    }
                }
            }

            for subagent_id in subagent_ids {
                if matches!(
                    latest_launch_status.get(&subagent_id),
                    Some(ToolCallStatus::Failed)
                ) {
                    let updated = tx.execute(
                        "UPDATE provider_subagents
                         SET status_json = ?1, updated_at = ?2
                         WHERE parent_agent_id = ?3
                           AND subagent_id = ?4
                           AND status_json = ?5",
                        params![
                            &failed_json,
                            &now_str,
                            &parent_id,
                            &subagent_id,
                            &running_json,
                        ],
                    )?;
                    healed += updated;
                }
            }
        }

        tx.commit()?;
        Ok(healed)
    }

    pub fn has_provider_subagent_events(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
    ) -> Result<bool, StoreError> {
        Ok(self.provider_subagent_event_count(parent_agent_id, subagent_id)? > 0)
    }

    pub fn provider_subagent_event_count(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
    ) -> Result<usize, StoreError> {
        let conn = self.read_conn()?;
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM provider_subagent_events
             WHERE parent_agent_id = ?1 AND subagent_id = ?2",
            params![parent_agent_id, subagent_id],
            |r| r.get(0),
        )?;
        Ok(count.max(0) as usize)
    }

    pub fn append_provider_subagent_event(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
        payload: TimelinePayload,
    ) -> Result<ProviderSubagentEvent, StoreError> {
        self.append_provider_subagent_event_upsert(parent_agent_id, subagent_id, payload)
            .map(|(ev, _)| ev)
    }

    /// Idempotently append or coalesce a provider-subagent timeline event.
    /// - Identical replays (`existing_json == payload_json`) or terminal-status downgrades
    ///   (`Completed`/`Failed`/`Canceled` -> `Running`) return `(existing, false)` with zero write.
    /// - Mutated updates (`existing_json != payload_json`, e.g. growing thinking or `Running -> Completed`
    ///   tool call) atomically `UPDATE` the existing row in place inside an `IMMEDIATE` transaction,
    ///   preserving its original `seq` & chronological timeline position while advancing a monotonic
    ///   `updated_seq` cursor so incremental catchup still observes the update.
    pub fn append_provider_subagent_event_upsert(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
        payload: TimelinePayload,
    ) -> Result<(ProviderSubagentEvent, bool), StoreError> {
        self.append_provider_subagent_event_upsert_with_key(
            parent_agent_id,
            subagent_id,
            payload,
            None,
        )
    }

    pub fn append_provider_subagent_event_upsert_with_key(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
        payload: TimelinePayload,
        dedupe_key_override: Option<&str>,
    ) -> Result<(ProviderSubagentEvent, bool), StoreError> {
        let (ev_opt, mutated) = self.append_provider_subagent_event_upsert_inner(
            parent_agent_id,
            subagent_id,
            payload,
            dedupe_key_override,
            None,
        )?;
        let ev = ev_opt.ok_or_else(|| {
            StoreError::InvalidArgument(
                "uncheckpointed provider subagent timeline append returned None".into(),
            )
        })?;
        Ok((ev, mutated))
    }

    /// Appends/upserts a provider subagent timeline event AND advances
    /// `pending_turn_replay_checkpoints` in ONE atomic SQLite transaction (R11-04).
    ///
    /// If checkpoint persistence fails, the entire SQLite transaction rolls back so the retry
    /// commits both the event (`mutated == true`) and checkpoint together and emits exactly one
    /// `ProviderSubagentTimelineLive` broadcast. Returns `Ok(None)` when `spill_index` was already
    /// committed earlier.
    #[allow(clippy::too_many_arguments)]
    pub fn append_provider_subagent_timeline_event_with_replay_checkpoint(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
        payload: TimelinePayload,
        message_id: &str,
        checkpoint_turn_id: &str,
        spill_index: u64,
        next_byte_offset: u64,
    ) -> Result<Option<(ProviderSubagentEvent, bool)>, StoreError> {
        self.append_provider_subagent_timeline_event_with_replay_checkpoint_and_key(
            parent_agent_id,
            subagent_id,
            payload,
            None,
            message_id,
            checkpoint_turn_id,
            spill_index,
            next_byte_offset,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn append_provider_subagent_timeline_event_with_replay_checkpoint_and_key(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
        payload: TimelinePayload,
        dedupe_key_override: Option<&str>,
        message_id: &str,
        checkpoint_turn_id: &str,
        spill_index: u64,
        next_byte_offset: u64,
    ) -> Result<Option<(ProviderSubagentEvent, bool)>, StoreError> {
        let (ev_opt, mutated) = self.append_provider_subagent_event_upsert_inner(
            parent_agent_id,
            subagent_id,
            payload,
            dedupe_key_override,
            Some((
                message_id,
                checkpoint_turn_id,
                spill_index,
                next_byte_offset,
            )),
        )?;
        Ok(ev_opt.map(|ev| (ev, mutated)))
    }

    fn append_provider_subagent_event_upsert_inner(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
        payload: TimelinePayload,
        dedupe_key_override: Option<&str>,
        replay_cp: Option<(&str, &str, u64, u64)>,
    ) -> Result<(Option<ProviderSubagentEvent>, bool), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if let Some((cp_msg_id, _, spill_index, _)) = replay_cp
            && Self::replay_checkpoint_already_committed_in_tx(
                &tx,
                parent_agent_id,
                cp_msg_id,
                spill_index,
            )?
        {
            tx.commit()?;
            return Ok((None, false));
        }
        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let payload_json = serde_json::to_string(&payload)?;
        let dedupe_key = dedupe_key_override
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .or_else(|| provider_subagent_dedupe_key(&payload));

        let (max_seq, max_upd): (i64, i64) = tx.query_row(
            "SELECT
                 COALESCE((SELECT MAX(seq) FROM provider_subagent_events), 0),
                 COALESCE((SELECT MAX(updated_seq) FROM provider_subagent_events), 0)",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        let next_updated_seq = max_seq.max(max_upd).saturating_add(1);

        if let Some(ref dkey) = dedupe_key {
            let existing: Option<(i64, String, String)> = tx
                .query_row(
                    "SELECT seq, payload_json, timestamp
                     FROM provider_subagent_events
                     WHERE parent_agent_id = ?1 AND subagent_id = ?2 AND dedupe_key = ?3
                     LIMIT 1",
                    params![parent_agent_id, subagent_id, dkey],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()?;
            if let Some((existing_seq, existing_json, existing_ts)) = existing {
                if existing_json == payload_json {
                    Self::upsert_replay_checkpoint_in_tx(&tx, parent_agent_id, replay_cp)?;
                    tx.commit()?;
                    return Ok((
                        Some(ProviderSubagentEvent {
                            seq: existing_seq as u64,
                            parent_agent_id: parent_agent_id.to_string(),
                            subagent_id: subagent_id.to_string(),
                            timestamp: parse_ts(&existing_ts),
                            payload,
                        }),
                        false,
                    ));
                }
                if let Ok(existing_payload) =
                    serde_json::from_str::<TimelinePayload>(&existing_json)
                    && should_ignore_provider_subagent_downgrade(&existing_payload, &payload)
                {
                    Self::upsert_replay_checkpoint_in_tx(&tx, parent_agent_id, replay_cp)?;
                    tx.commit()?;
                    return Ok((
                        Some(ProviderSubagentEvent {
                            seq: existing_seq as u64,
                            parent_agent_id: parent_agent_id.to_string(),
                            subagent_id: subagent_id.to_string(),
                            timestamp: parse_ts(&existing_ts),
                            payload: existing_payload,
                        }),
                        false,
                    ));
                }
                tx.execute(
                    "UPDATE provider_subagent_events
                     SET payload_json = ?1, updated_seq = ?2
                     WHERE seq = ?3",
                    params![payload_json, next_updated_seq, existing_seq],
                )?;
                Self::upsert_replay_checkpoint_in_tx(&tx, parent_agent_id, replay_cp)?;
                tx.commit()?;
                return Ok((
                    Some(ProviderSubagentEvent {
                        seq: existing_seq as u64,
                        parent_agent_id: parent_agent_id.to_string(),
                        subagent_id: subagent_id.to_string(),
                        timestamp: parse_ts(&existing_ts),
                        payload,
                    }),
                    true,
                ));
            } else {
                // Pre-upgrade replay guard: if an upgraded daemon replays an earlier transcript step
                // (`notice:error_burst:<N>` / `notice:compaction:<N>` / `notice:step:<N>`) against a
                // pre-existing subagent that already persisted legacy `notice:{level}:{message}` rows
                // AND already advanced past step `N`, do not append out-of-order rows at the tail.
                if let Some(notice_step) = extract_scoped_notice_step(dkey)
                    && let Some((legacy_seq, legacy_ts)) = find_pre_upgrade_replayed_notice_in_tx(
                        &tx,
                        parent_agent_id,
                        subagent_id,
                        notice_step,
                    )?
                {
                    Self::upsert_replay_checkpoint_in_tx(&tx, parent_agent_id, replay_cp)?;
                    tx.commit()?;
                    return Ok((
                        Some(ProviderSubagentEvent {
                            seq: legacy_seq as u64,
                            parent_agent_id: parent_agent_id.to_string(),
                            subagent_id: subagent_id.to_string(),
                            timestamp: parse_ts(&legacy_ts),
                            payload,
                        }),
                        false,
                    ));
                }

                // Self-heal legacy pre-dedupe_key rows when an identical non-notice payload is
                // replayed on restart. Notice rows are intentionally excluded because unkeyed
                // notices live with `dedupe_key IS NULL` and pre-upgrade notice replay is already
                // guarded by `find_pre_upgrade_replayed_notice_in_tx`.
                if !matches!(payload, TimelinePayload::Notice { .. }) {
                    let legacy_match: Option<(i64, String)> = tx
                        .query_row(
                            "SELECT seq, timestamp
                             FROM provider_subagent_events
                             WHERE parent_agent_id = ?1
                               AND subagent_id = ?2
                               AND dedupe_key IS NULL
                               AND payload_json = ?3
                             ORDER BY seq DESC
                             LIMIT 1",
                            params![parent_agent_id, subagent_id, payload_json],
                            |r| Ok((r.get(0)?, r.get(1)?)),
                        )
                        .optional()?;
                    if let Some((legacy_seq, legacy_ts)) = legacy_match {
                        tx.execute(
                            "UPDATE provider_subagent_events SET dedupe_key = ?1 WHERE seq = ?2",
                            params![dkey, legacy_seq],
                        )?;
                        Self::upsert_replay_checkpoint_in_tx(&tx, parent_agent_id, replay_cp)?;
                        tx.commit()?;
                        return Ok((
                            Some(ProviderSubagentEvent {
                                seq: legacy_seq as u64,
                                parent_agent_id: parent_agent_id.to_string(),
                                subagent_id: subagent_id.to_string(),
                                timestamp: parse_ts(&legacy_ts),
                                payload,
                            }),
                            false,
                        ));
                    }
                }
            }
        } else if matches!(payload, TimelinePayload::Notice { .. }) {
            // Unkeyed notices coalesce ONLY against the immediately preceding trailing row so
            // consecutive retry attempts update one row in place while separated bursts never
            // swallow attempts 1..k into an earlier historical burst.
            let trailing: Option<(i64, String, String)> = tx
                .query_row(
                    "SELECT seq, payload_json, timestamp
                     FROM provider_subagent_events
                     WHERE parent_agent_id = ?1 AND subagent_id = ?2
                     ORDER BY seq DESC
                     LIMIT 1",
                    params![parent_agent_id, subagent_id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()?;
            if let Some((last_seq, last_json, last_ts)) = trailing {
                if last_json == payload_json {
                    Self::upsert_replay_checkpoint_in_tx(&tx, parent_agent_id, replay_cp)?;
                    tx.commit()?;
                    return Ok((
                        Some(ProviderSubagentEvent {
                            seq: last_seq as u64,
                            parent_agent_id: parent_agent_id.to_string(),
                            subagent_id: subagent_id.to_string(),
                            timestamp: parse_ts(&last_ts),
                            payload,
                        }),
                        false,
                    ));
                }
                if let Ok(last_payload) = serde_json::from_str::<TimelinePayload>(&last_json)
                    && is_retry_notice_pair(&last_payload, &payload)
                {
                    if should_ignore_provider_subagent_downgrade(&last_payload, &payload) {
                        Self::upsert_replay_checkpoint_in_tx(&tx, parent_agent_id, replay_cp)?;
                        tx.commit()?;
                        return Ok((
                            Some(ProviderSubagentEvent {
                                seq: last_seq as u64,
                                parent_agent_id: parent_agent_id.to_string(),
                                subagent_id: subagent_id.to_string(),
                                timestamp: parse_ts(&last_ts),
                                payload: last_payload,
                            }),
                            false,
                        ));
                    }
                    tx.execute(
                        "UPDATE provider_subagent_events
                         SET payload_json = ?1, updated_seq = ?2
                         WHERE seq = ?3",
                        params![payload_json, next_updated_seq, last_seq],
                    )?;
                    Self::upsert_replay_checkpoint_in_tx(&tx, parent_agent_id, replay_cp)?;
                    tx.commit()?;
                    return Ok((
                        Some(ProviderSubagentEvent {
                            seq: last_seq as u64,
                            parent_agent_id: parent_agent_id.to_string(),
                            subagent_id: subagent_id.to_string(),
                            timestamp: parse_ts(&last_ts),
                            payload,
                        }),
                        true,
                    ));
                }
            }
        }

        tx.execute(
            "INSERT INTO provider_subagent_events
                (parent_agent_id, subagent_id, timestamp, payload_json, dedupe_key, updated_seq)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                parent_agent_id,
                subagent_id,
                now_str,
                payload_json,
                dedupe_key.as_deref(),
                next_updated_seq
            ],
        )?;
        let seq = tx.last_insert_rowid() as u64;
        if (seq as i64) > next_updated_seq {
            tx.execute(
                "UPDATE provider_subagent_events SET updated_seq = ?1 WHERE seq = ?2",
                params![seq as i64, seq as i64],
            )?;
        }
        Self::upsert_replay_checkpoint_in_tx(&tx, parent_agent_id, replay_cp)?;
        tx.commit()?;
        Ok((
            Some(ProviderSubagentEvent {
                seq,
                parent_agent_id: parent_agent_id.to_string(),
                subagent_id: subagent_id.to_string(),
                timestamp: now,
                payload,
            }),
            true,
        ))
    }

    pub fn fetch_provider_subagent_events_since(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
        since_seq: u64,
        limit: usize,
    ) -> Result<(Vec<ProviderSubagentEvent>, bool), StoreError> {
        let conn = self.read_conn()?;
        let fetch_limit = (limit.saturating_add(1)) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, parent_agent_id, subagent_id, timestamp, payload_json
             FROM provider_subagent_events
             WHERE parent_agent_id = ?1
               AND subagent_id = ?2
               AND COALESCE(updated_seq, seq) > ?3
             ORDER BY seq ASC
             LIMIT ?4",
        )?;
        let mut events = Vec::new();
        let rows = stmt.query_map(
            params![parent_agent_id, subagent_id, since_seq as i64, fetch_limit],
            |row| {
                Ok((
                    row.get::<_, i64>(0)? as u64,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                    row.get::<_, String>(4)?,
                ))
            },
        )?;
        for r in rows {
            let (seq, pid, sid, ts_s, payload_s) = r?;
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&payload_s) {
                events.push(ProviderSubagentEvent {
                    seq,
                    parent_agent_id: pid,
                    subagent_id: sid,
                    timestamp: parse_ts(&ts_s),
                    payload,
                });
            }
        }
        let has_more = events.len() > limit;
        if has_more {
            events.truncate(limit);
        }
        Ok((events, has_more))
    }
}

fn map_profile_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<AgentProfile> {
    let provider_s: String = row.get(2)?;
    let effort_opt: Option<String> = row.get(4)?;
    let mode_s: String = row.get(5)?;
    let mcp_s: String = row.get(8)?;
    let created_s: String = row.get(9)?;
    let updated_s: String = row.get(10)?;
    let fast_mode: bool = row.get::<_, i32>(11).unwrap_or(0) != 0;
    let acp_agent_id: Option<String> = row.get(12).unwrap_or(None);
    Ok(AgentProfile {
        profile_id: row.get(0)?,
        name: row.get(1)?,
        provider: serde_json::from_str(&provider_s)
            .unwrap_or(orbit_protocol::ProviderKind::Antigravity),
        acp_agent_id,
        model: row.get(3)?,
        effort: effort_opt
            .as_deref()
            .and_then(|s| serde_json::from_str(s).ok()),
        fast_mode,
        mode: serde_json::from_str(&mode_s).unwrap_or(SessionMode::AcceptEdits),
        when_to_use: row.get(6)?,
        system_prompt_append: row.get(7)?,
        mcp_policy: serde_json::from_str::<McpToolPolicy>(&mcp_s).unwrap_or_default(),
        created_at: parse_ts(&created_s),
        updated_at: parse_ts(&updated_s),
    })
}

fn map_schedule_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ScheduleSpec> {
    let kind_s: String = row.get(1)?;
    let status_s: String = row.get(6)?;
    let target_s: String = row.get(7)?;
    let max_runs_opt: Option<i64> = row.get(8)?;
    let run_count: i64 = row.get(9)?;
    let expires_opt: Option<String> = row.get(10)?;
    let last_run_opt: Option<String> = row.get(11)?;
    let next_run_opt: Option<String> = row.get(12)?;
    let created_s: String = row.get(14)?;
    let updated_s: String = row.get(15)?;
    let mesh_scope_opt: Option<String> = row.get(16)?;
    let target: ScheduleTarget =
        serde_json::from_str(&target_s).unwrap_or_else(|_| ScheduleTarget::ExistingAgent {
            agent_id: String::new(),
        });
    let mesh_scope = mesh_scope_opt
        .as_deref()
        .and_then(|s| serde_json::from_str::<MeshScope>(s).ok());
    Ok(ScheduleSpec {
        schedule_id: row.get(0)?,
        kind: if kind_s == "heartbeat" {
            ScheduleKind::Heartbeat
        } else {
            ScheduleKind::Schedule
        },
        name: row.get(2)?,
        cron_expr: row.get(3)?,
        timezone: row.get(4)?,
        prompt: row.get(5)?,
        status: match status_s.as_str() {
            "paused" => ScheduleStatus::Paused,
            "completed" => ScheduleStatus::Completed,
            _ => ScheduleStatus::Active,
        },
        target,
        max_runs: max_runs_opt.map(|v| v.max(0) as u32),
        run_count: run_count.max(0) as u32,
        expires_at: expires_opt.as_deref().map(parse_ts),
        last_run_at: last_run_opt.as_deref().map(parse_ts),
        next_run_at: next_run_opt.as_deref().map(parse_ts),
        created_by_agent: row.get(13)?,
        mesh_scope,
        created_at: parse_ts(&created_s),
        updated_at: parse_ts(&updated_s),
    })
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

fn provider_subagent_dedupe_key(payload: &TimelinePayload) -> Option<String> {
    match payload {
        TimelinePayload::AssistantThinking { item_id, .. } if !item_id.is_empty() => {
            Some(format!("thinking:{item_id}"))
        }
        TimelinePayload::AssistantMessage { item_id, .. } if !item_id.is_empty() => {
            Some(format!("msg:{item_id}"))
        }
        TimelinePayload::ToolCall { call_id, .. } if !call_id.is_empty() => {
            Some(format!("tool:{call_id}"))
        }
        TimelinePayload::UserPrompt { message_id, .. } if !message_id.is_empty() => {
            Some(format!("user:{message_id}"))
        }
        // Notices intentionally do NOT deduplicate globally by `{level}:{message}`: doing so
        // causes later retry bursts (`API error (attempt 1..k)`) or repeated compactions to
        // collide with historical rows from earlier steps. Step/burst-scoped keys are passed via
        // `dedupe_key_override`, while unkeyed notices coalesce strictly against the trailing row.
        _ => None,
    }
}

fn is_retry_notice_pair(existing: &TimelinePayload, incoming: &TimelinePayload) -> bool {
    match (existing, incoming) {
        (
            TimelinePayload::Notice { message: m1, .. },
            TimelinePayload::Notice { message: m2, .. },
        ) => {
            orbit_protocol::parse_api_retry_notice(m1).is_some()
                && orbit_protocol::parse_api_retry_notice(m2).is_some()
        }
        _ => false,
    }
}

fn should_ignore_provider_subagent_downgrade(
    existing: &TimelinePayload,
    incoming: &TimelinePayload,
) -> bool {
    if matches!(
        incoming,
        TimelinePayload::ToolCall {
            status: orbit_protocol::ToolCallStatus::Running,
            ..
        }
    ) && matches!(
        existing,
        TimelinePayload::ToolCall {
            status: orbit_protocol::ToolCallStatus::Completed
                | orbit_protocol::ToolCallStatus::Failed
                | orbit_protocol::ToolCallStatus::Denied,
            ..
        }
    ) {
        return true;
    }

    if let (
        TimelinePayload::Notice {
            level: existing_level,
            message: existing_msg,
        },
        TimelinePayload::Notice {
            level: incoming_level,
            message: incoming_msg,
        },
    ) = (existing, incoming)
        && let (Some(prev), Some(next)) = (
            orbit_protocol::parse_api_retry_notice(existing_msg),
            orbit_protocol::parse_api_retry_notice(incoming_msg),
        )
    {
        if next.attempt < prev.attempt {
            return true;
        }
        if next.attempt == prev.attempt
            && existing_level == "error"
            && incoming_level != "error"
            && !next.already_recovered
        {
            return true;
        }
    }

    false
}

fn extract_scoped_notice_step(dkey: &str) -> Option<u64> {
    for prefix in ["notice:error_burst:", "notice:compaction:", "notice:step:"] {
        if let Some(rest) = dkey.strip_prefix(prefix) {
            return rest.trim().parse::<u64>().ok();
        }
    }
    None
}

fn extract_subagent_dedupe_step(dkey: &str) -> Option<u64> {
    if let Some(n) = extract_scoped_notice_step(dkey) {
        return Some(n);
    }
    for prefix in [
        "thinking:wake_th_",
        "msg:wake_msg_",
        "user:sub_msg_",
        "tool:wake_tool_",
    ] {
        if let Some(rest) = dkey.strip_prefix(prefix) {
            let digits_end = rest
                .find(|c: char| !c.is_ascii_digit())
                .unwrap_or(rest.len());
            if digits_end > 0 {
                return rest[..digits_end].parse::<u64>().ok();
            }
        }
    }
    None
}

fn find_pre_upgrade_replayed_notice_in_tx(
    tx: &rusqlite::Transaction<'_>,
    parent_agent_id: &str,
    subagent_id: &str,
    notice_step: u64,
) -> Result<Option<(i64, String)>, StoreError> {
    let legacy_notice: Option<(i64, String)> = tx
        .query_row(
            "SELECT seq, timestamp
             FROM provider_subagent_events
             WHERE parent_agent_id = ?1
               AND subagent_id = ?2
               AND dedupe_key LIKE 'notice:%'
               AND dedupe_key NOT LIKE 'notice:error_burst:%'
               AND dedupe_key NOT LIKE 'notice:compaction:%'
               AND dedupe_key NOT LIKE 'notice:step:%'
             ORDER BY seq DESC
             LIMIT 1",
            params![parent_agent_id, subagent_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let Some(found) = legacy_notice else {
        return Ok(None);
    };

    let mut stmt = tx.prepare(
        "SELECT dedupe_key
         FROM provider_subagent_events
         WHERE parent_agent_id = ?1
           AND subagent_id = ?2
           AND dedupe_key IS NOT NULL",
    )?;
    let rows = stmt.query_map(params![parent_agent_id, subagent_id], |r| {
        r.get::<_, String>(0)
    })?;
    let mut max_step = 0u64;
    for key_res in rows {
        let k = key_res?;
        if let Some(step) = extract_subagent_dedupe_step(&k) {
            max_step = max_step.max(step);
        }
    }
    if max_step > notice_step {
        Ok(Some(found))
    } else {
        Ok(None)
    }
}

fn schedule_run_status_str(status: ScheduleRunStatus) -> &'static str {
    match status {
        ScheduleRunStatus::Running => "running",
        ScheduleRunStatus::Succeeded => "succeeded",
        ScheduleRunStatus::Failed => "failed",
        ScheduleRunStatus::Skipped => "skipped",
    }
}

fn parse_schedule_run_status(s: &str) -> ScheduleRunStatus {
    match s {
        "succeeded" => ScheduleRunStatus::Succeeded,
        "failed" => ScheduleRunStatus::Failed,
        "skipped" => ScheduleRunStatus::Skipped,
        _ => ScheduleRunStatus::Running,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::ProviderKind;

    #[test]
    fn reconcile_failed_launch_provider_subagents_heals_only_failed_zero_event_rows() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();

        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "orbit".into(),
                cwd: "/workspace/orbit".into(),
                git_branch: Some("main".into()),
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");

        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_parent".into(),
                    workspace_id: "ws_1".into(),
                    cwd: "/workspace/orbit".into(),
                    title: "Parent".into(),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::AcceptEdits,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                },
                None,
            )
            .expect("upsert parent");

        let make_desc = |id: &str| ProviderSubagentDescriptor {
            parent_agent_id: "ag_parent".into(),
            subagent_id: id.into(),
            parent_subagent_id: None,
            title: format!("Role {id}"),
            subtitle: None,
            model: None,
            status: ProviderSubagentStatus::Running,
            created_at: now,
            updated_at: now,
        };

        // 1. Failed launch with zero events -> MUST heal to Failed.
        store
            .upsert_provider_subagent(&make_desc("sub_failed_zero"))
            .expect("upsert failed_zero");
        store
            .append_timeline_event(
                "ag_parent",
                1,
                Some("turn_1"),
                TimelinePayload::ToolCall {
                    call_id: "call_1".into(),
                    status: ToolCallStatus::Running,
                    detail: ToolCallDetail::Subagent {
                        child_agent_id: Some("sub_failed_zero".into()),
                        role: "Stage File Drop Unifier".into(),
                        prompt_preview: "Unify file drop".into(),
                        provider: None,
                        model: None,
                        error_preview: None,
                    },
                    background_task: None,
                },
            )
            .expect("append running launch");
        store
            .append_timeline_event(
                "ag_parent",
                1,
                Some("turn_1"),
                TimelinePayload::ToolCall {
                    call_id: "call_1".into(),
                    status: ToolCallStatus::Failed,
                    detail: ToolCallDetail::Subagent {
                        child_agent_id: Some("sub_failed_zero".into()),
                        role: "Stage File Drop Unifier".into(),
                        prompt_preview: "Unify file drop".into(),
                        provider: None,
                        model: None,
                        error_preview: None,
                    },
                    background_task: None,
                },
            )
            .expect("append failed launch");

        // 2. Active healthy launch (Completed launch call, still running) -> MUST stay Running.
        store
            .upsert_provider_subagent(&make_desc("sub_active_ok"))
            .expect("upsert active_ok");
        store
            .append_timeline_event(
                "ag_parent",
                1,
                Some("turn_1"),
                TimelinePayload::ToolCall {
                    call_id: "call_2".into(),
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::Subagent {
                        child_agent_id: Some("sub_active_ok".into()),
                        role: "Sidebar Worker".into(),
                        prompt_preview: "Upgrade sidebar".into(),
                        provider: None,
                        model: None,
                        error_preview: None,
                    },
                    background_task: None,
                },
            )
            .expect("append completed launch");

        // 3. Subagent with existing subagent events (even if launch call failed) -> MUST stay Running.
        store
            .upsert_provider_subagent(&make_desc("sub_has_events"))
            .expect("upsert has_events");
        store
            .append_timeline_event(
                "ag_parent",
                1,
                Some("turn_1"),
                TimelinePayload::ToolCall {
                    call_id: "call_3".into(),
                    status: ToolCallStatus::Failed,
                    detail: ToolCallDetail::Subagent {
                        child_agent_id: Some("sub_has_events".into()),
                        role: "Partial Worker".into(),
                        prompt_preview: "Run task".into(),
                        provider: None,
                        model: None,
                        error_preview: None,
                    },
                    background_task: None,
                },
            )
            .expect("append failed launch for has_events");
        store
            .append_provider_subagent_event(
                "ag_parent",
                "sub_has_events",
                TimelinePayload::AssistantMessage {
                    item_id: "m1".into(),
                    text: "Started work".into(),
                    streaming: false,
                },
            )
            .expect("append subagent event");

        let healed = store
            .reconcile_failed_launch_provider_subagents()
            .expect("reconcile");
        assert_eq!(healed, 1);

        let subs = store
            .list_provider_subagents("ag_parent")
            .expect("list provider subagents");
        let statuses: HashMap<String, ProviderSubagentStatus> = subs
            .into_iter()
            .map(|s| (s.subagent_id, s.status))
            .collect();
        assert_eq!(
            statuses.get("sub_failed_zero"),
            Some(&ProviderSubagentStatus::Failed)
        );
        assert_eq!(
            statuses.get("sub_active_ok"),
            Some(&ProviderSubagentStatus::Running)
        );
        assert_eq!(
            statuses.get("sub_has_events"),
            Some(&ProviderSubagentStatus::Running)
        );

        // Idempotent on subsequent daemon restarts.
        let healed_again = store
            .reconcile_failed_launch_provider_subagents()
            .expect("reconcile again");
        assert_eq!(healed_again, 0);
    }

    fn connected_host(reg: &str, mesh: &str, hid: &str, label: &str) -> StoredConnectedHost {
        let now = Utc::now();
        StoredConnectedHost {
            registration_id: reg.into(),
            mesh_id: mesh.into(),
            host_id: Some(hid.into()),
            label: label.into(),
            daemon_pubkey_b64: format!("pk_{hid}"),
            direct_endpoints: vec![],
            relay_url: Some("wss://relay.example.com".into()),
            pairing_secret: format!("sec_{reg}"),
            token_id: Some(format!("tok_{reg}")),
            ssh_alias: None,
            remote_daemon_port: Some(6868),
            cached_hostname: Some(format!("hn_{hid}")),
            cached_providers: vec![ProviderKind::ClaudeCode],
            updated_at_ms: 100,
            enabled: true,
            created_at: now,
            updated_at: now,
        }
    }

    #[test]
    fn connected_host_cache_preserves_edits_and_cannot_recreate_a_peer() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let mut row = connected_host("reg", "mesh", "peer", "Old");
        store.upsert_connected_host(&row).expect("register");
        let read = || store.get_connected_host("reg").expect("read");
        let refresh = || {
            store
                .update_connected_host_cache("reg", "peer", "new", &[ProviderKind::Codex])
                .expect("cache")
        };
        row.label = "Edited".into();
        row.updated_at_ms += 1;
        store.upsert_connected_host(&row).expect("rename");
        refresh();
        row.cached_hostname = Some("new".into());
        row.cached_providers = vec![ProviderKind::Codex];
        assert_eq!(read().as_ref(), Some(&row));
        store
            .update_connected_host_cache("reg", "peer", "", &[])
            .expect("empty");
        store
            .update_connected_host_cache("reg", "other", "unrelated", &[])
            .expect("other peer");
        assert_eq!(read().as_ref(), Some(&row));

        row.enabled = false;
        row.cached_hostname = Some("offline".into());
        store.upsert_connected_host(&row).expect("disable");
        refresh();
        assert_eq!(read().as_ref(), Some(&row));
        store.delete_connected_host("reg").expect("remove");
        refresh();
        assert!(read().is_none());
    }

    #[test]
    fn scoped_connected_hosts_tombstones_and_mesh_tokens_lifecycle() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();

        store
            .upsert_connected_host(&connected_host(
                "ch_a",
                "mesh_alice",
                "host_mac_a",
                "MacBook Pro",
            ))
            .expect("alice host");
        store
            .upsert_connected_host(&connected_host(
                "ch_b",
                "mesh_bob",
                "host_mac_b",
                "MacBook Pro",
            ))
            .expect("bob host");

        assert_eq!(
            store
                .list_distinct_connected_host_meshes()
                .expect("list distinct meshes"),
            vec!["mesh_alice", "mesh_bob"]
        );
        assert_eq!(
            store
                .list_connected_hosts_for_mesh("mesh_alice")
                .expect("list alice mesh")
                .len(),
            1
        );
        assert_eq!(
            store
                .get_connected_host_in_mesh("mesh_bob", "host_mac_a")
                .expect("query bob mesh"),
            None
        );
        assert_eq!(
            store
                .get_connected_host_in_mesh("mesh_bob", "host_mac_b")
                .expect("query bob host b")
                .expect("bob host b exists")
                .cached_hostname
                .as_deref(),
            Some("hn_host_mac_b")
        );

        // LWW Tombstones
        store
            .upsert_mesh_tombstone("mesh_alice", "host_old", 500)
            .expect("tombstone 500");
        store
            .upsert_mesh_tombstone("mesh_alice", "host_old", 300)
            .expect("older tombstone ignored");
        assert_eq!(
            store
                .get_mesh_tombstone("mesh_alice", "host_old")
                .expect("get tombstone"),
            Some(500)
        );
        assert_eq!(
            store
                .list_mesh_tombstones("mesh_alice")
                .expect("list tombstones")
                .get("host_old"),
            Some(&500)
        );
        store
            .clear_mesh_tombstone("mesh_alice", "host_old")
            .expect("clear");
        assert_eq!(
            store
                .get_mesh_tombstone("mesh_alice", "host_old")
                .expect("tombstone cleared"),
            None
        );

        // Scoped Mesh Tokens
        let tok_active = StoredMeshToken {
            token_id: "mt_1".into(),
            mesh_id: "mesh_alice".into(),
            peer_host_id: "host_devbox".into(),
            label: "Devbox".into(),
            secret: "secret_token_alpha_1234567890".into(),
            allowed_host_ids: vec!["host_spark".into()],
            created_at: now,
            expires_at: Some(now + chrono::Duration::hours(1)),
            revoked_at: None,
            last_used_at: None,
        };
        let tok_bob = StoredMeshToken {
            token_id: "mt_bob".into(),
            mesh_id: "mesh_bob".into(),
            peer_host_id: "host_devbox".into(),
            label: "Devbox".into(),
            secret: "secret_token_bob_1234567890".into(),
            allowed_host_ids: vec!["host_mac_b".into()],
            created_at: now,
            expires_at: None,
            revoked_at: None,
            last_used_at: None,
        };
        let tok_expired = StoredMeshToken {
            token_id: "mt_exp".into(),
            mesh_id: "mesh_alice".into(),
            peer_host_id: "host_old".into(),
            label: "Old".into(),
            secret: "secret_expired_1234567890".into(),
            allowed_host_ids: vec![],
            created_at: now - chrono::Duration::hours(2),
            expires_at: Some(now - chrono::Duration::minutes(5)),
            revoked_at: None,
            last_used_at: None,
        };
        store.upsert_mesh_token(&tok_active).expect("upsert active");
        store.upsert_mesh_token(&tok_bob).expect("upsert bob");
        store
            .upsert_mesh_token(&tok_expired)
            .expect("upsert expired");

        assert!(
            store
                .find_active_mesh_token_by_secret("secret_token_alpha_1234567890", now)
                .expect("find active token")
                .is_some()
        );
        assert!(
            store
                .find_active_mesh_token_by_secret("secret_expired_1234567890", now)
                .expect("find expired token")
                .is_none()
        );
        assert!(
            store
                .is_mesh_token_active("mt_1", "secret_token_alpha_1234567890", now)
                .expect("check active token")
        );
        assert!(
            !store
                .is_mesh_token_active("mt_1", "wrong", now)
                .expect("wrong token check")
        );

        assert_eq!(store.prune_expired_mesh_tokens(now).expect("prune"), 1);
        // Cross-mesh revocation scoped to mesh_alice must NEVER revoke Bob's token by token_id
        assert_eq!(
            store
                .revoke_mesh_tokens(Some("mt_bob"), Some("mesh_alice"), None, now)
                .expect("cross-mesh revoke"),
            0
        );
        assert!(
            store
                .is_mesh_token_active("mt_bob", "secret_token_bob_1234567890", now)
                .expect("bob token remains active")
        );

        let revoked = store
            .revoke_mesh_tokens(Some("mt_1"), Some("mesh_alice"), None, now)
            .expect("revoke");
        assert_eq!(revoked, 1);
        assert!(
            !store
                .is_mesh_token_active("mt_1", "secret_token_alpha_1234567890", now)
                .expect("revoked token inactive")
        );
        assert!(
            store
                .find_active_mesh_token_by_secret("secret_token_alpha_1234567890", now)
                .expect("lookup revoked")
                .is_none()
        );

        // Schedule mesh_scope persistence
        let sched = ScheduleSpec {
            schedule_id: "sch_scoped".into(),
            kind: ScheduleKind::Schedule,
            name: "Nightly".into(),
            cron_expr: "0 2 * * *".into(),
            timezone: None,
            prompt: "Run".into(),
            status: ScheduleStatus::Active,
            target: ScheduleTarget::ExistingAgent {
                agent_id: "ag_1".into(),
            },
            max_runs: None,
            run_count: 0,
            expires_at: None,
            last_run_at: None,
            next_run_at: None,
            created_by_agent: None,
            mesh_scope: MeshScope::new("mesh_alice", vec!["host_spark".into()]),
            created_at: now,
            updated_at: now,
        };
        store.upsert_schedule(&sched).expect("upsert sched");
        let loaded_sched = store
            .get_schedule("sch_scoped")
            .expect("get schedule")
            .expect("schedule present");
        assert_eq!(loaded_sched.mesh_scope, sched.mesh_scope);
    }

    #[test]
    fn settle_running_provider_subagents_updates_only_running_rows_for_parent() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let t0 = Utc::now() - chrono::Duration::minutes(5);
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_psub".into(),
                title: "Subagent Test".into(),
                cwd: "/tmp/ws_psub".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: t0,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert workspace");
        for aid in ["ag_parent_1", "ag_parent_2"] {
            store
                .upsert_agent(
                    &AgentSummary {
                        agent_id: aid.into(),
                        workspace_id: "ws_psub".into(),
                        cwd: "/tmp/ws_psub".into(),
                        title: aid.into(),
                        provider: ProviderKind::ClaudeCode,
                        model: None,
                        effort: None,
                        fast_mode: false,
                        mode: SessionMode::Default,
                        status: AgentStatus::Running {
                            turn_id: "t1".into(),
                        },
                        parent_agent_id: None,
                        parent_host_id: None,
                        latest_seq: 0,
                        timeline_epoch: 0,
                        created_at: t0,
                        updated_at: t0,
                        archived_at: None,
                        background: false,
                        auto_archive: false,
                        profile_id: None,
                        labels: HashMap::new(),
                        attention: AttentionState::None,
                        last_activity_at: Some(t0),
                        last_human_prompt_at: None,
                        queued_prompts: Vec::new(),
                        read_seq: 0,
                        is_pinned: false,
                        pinned_order: 0,
                        handle: None,
                        cluster_suggestion: None,
                        task_summary: None,
                        forked_from_agent_id: None,
                        forked_at_seq: None,
                        acp_agent_id: None,
                        has_pending_async_work: false,
                        waiting_on: None,
                        foreground_started_at_ms: None,
                        foreground_phase: None,
                    },
                    None,
                )
                .expect("upsert agent");
        }

        store
            .upsert_provider_subagent(&ProviderSubagentDescriptor {
                subagent_id: "sub_run".into(),
                parent_agent_id: "ag_parent_1".into(),
                parent_subagent_id: None,
                title: "Running worker".into(),
                subtitle: None,
                model: Some("claude-haiku-4-5".into()),
                status: ProviderSubagentStatus::Running,
                created_at: t0,
                updated_at: t0,
            })
            .expect("upsert running");
        store
            .upsert_provider_subagent(&ProviderSubagentDescriptor {
                subagent_id: "sub_done".into(),
                parent_agent_id: "ag_parent_1".into(),
                parent_subagent_id: None,
                title: "Completed worker".into(),
                subtitle: None,
                model: None,
                status: ProviderSubagentStatus::Completed,
                created_at: t0,
                updated_at: t0,
            })
            .expect("upsert completed");
        store
            .upsert_provider_subagent(&ProviderSubagentDescriptor {
                subagent_id: "sub_other".into(),
                parent_agent_id: "ag_parent_2".into(),
                parent_subagent_id: None,
                title: "Other parent worker".into(),
                subtitle: None,
                model: None,
                status: ProviderSubagentStatus::Running,
                created_at: t0,
                updated_at: t0,
            })
            .expect("upsert other");

        let settled = store
            .settle_running_provider_subagents_for_agent(
                "ag_parent_1",
                ProviderSubagentStatus::Canceled,
            )
            .expect("settle running");
        assert_eq!(settled.len(), 1);
        assert_eq!(settled[0].subagent_id, "sub_run");
        assert_eq!(settled[0].status, ProviderSubagentStatus::Canceled);
        assert!(settled[0].updated_at > t0);

        let p1_subs = store
            .list_provider_subagents("ag_parent_1")
            .expect("list p1");
        assert_eq!(p1_subs.len(), 2);
        assert_eq!(
            p1_subs
                .iter()
                .find(|s| s.subagent_id == "sub_run")
                .map(|s| s.status),
            Some(ProviderSubagentStatus::Canceled)
        );
        assert_eq!(
            p1_subs
                .iter()
                .find(|s| s.subagent_id == "sub_done")
                .map(|s| s.status),
            Some(ProviderSubagentStatus::Completed)
        );

        let p2_subs = store
            .list_provider_subagents("ag_parent_2")
            .expect("list p2");
        assert_eq!(p2_subs[0].status, ProviderSubagentStatus::Running);
    }

    #[test]
    fn provider_subagent_retry_bursts_coalesce_in_place_without_swallowing_later_bursts() {
        let store = OrbitStore::open_in_memory().expect("open store");

        // Burst 1 (step 10): attempts 1..2 coalesce into ONE row in place.
        let (b1_a1, mut1) = store
            .append_provider_subagent_event_upsert_with_key(
                "ag_parent",
                "sub_1",
                TimelinePayload::Notice {
                    level: "warning".into(),
                    message: "API error (attempt 1): HTTP 503 No capacity".into(),
                },
                Some("notice:error_burst:10"),
            )
            .expect("burst 1 attempt 1");
        assert!(mut1);
        let (b1_a2, mut2) = store
            .append_provider_subagent_event_upsert_with_key(
                "ag_parent",
                "sub_1",
                TimelinePayload::Notice {
                    level: "warning".into(),
                    message: "API error (attempt 2): HTTP 503 No capacity".into(),
                },
                Some("notice:error_burst:10"),
            )
            .expect("burst 1 attempt 2");
        assert!(mut2);
        assert_eq!(b1_a1.seq, b1_a2.seq, "same burst must update in place");

        // Intervening work at step 12.
        let (work_ev, _) = store
            .append_provider_subagent_event_upsert(
                "ag_parent",
                "sub_1",
                TimelinePayload::AssistantThinking {
                    item_id: "wake_th_12".into(),
                    text: "Recovered and continuing".into(),
                },
            )
            .expect("work step");
        assert!(work_ev.seq > b1_a1.seq);

        // Burst 2 (step 20): attempt 1 MUST NOT collide with Burst 1's attempt 1!
        let (b2_a1, mut_b2_1) = store
            .append_provider_subagent_event_upsert_with_key(
                "ag_parent",
                "sub_1",
                TimelinePayload::Notice {
                    level: "warning".into(),
                    message: "API error (attempt 1): HTTP 503 No capacity".into(),
                },
                Some("notice:error_burst:20"),
            )
            .expect("burst 2 attempt 1");
        assert!(mut_b2_1);
        assert!(
            b2_a1.seq > work_ev.seq,
            "second burst must insert after intervening work rather than colliding with burst 1"
        );

        let (b2_a8, mut_b2_8) = store
            .append_provider_subagent_event_upsert_with_key(
                "ag_parent",
                "sub_1",
                TimelinePayload::Notice {
                    level: "error".into(),
                    message: "API error (attempt 8): HTTP 503 No capacity".into(),
                },
                Some("notice:error_burst:20"),
            )
            .expect("burst 2 attempt 8");
        assert!(mut_b2_8);
        assert_eq!(b2_a8.seq, b2_a1.seq);

        // Daemon restart replaying lower attempts (attempt 1..7) for Burst 2 must be a 0-write no-op!
        let (replayed_a1, mut_replay) = store
            .append_provider_subagent_event_upsert_with_key(
                "ag_parent",
                "sub_1",
                TimelinePayload::Notice {
                    level: "warning".into(),
                    message: "API error (attempt 1): HTTP 503 No capacity".into(),
                },
                Some("notice:error_burst:20"),
            )
            .expect("replay burst 2 attempt 1");
        assert!(!mut_replay, "lower-attempt restart replay must not mutate");
        assert!(matches!(
            replayed_a1.payload,
            TimelinePayload::Notice {
                ref level,
                ref message,
            } if level == "error" && message == "API error (attempt 8): HTTP 503 No capacity"
        ));

        let (all, _) = store
            .fetch_provider_subagent_events_since("ag_parent", "sub_1", 0, 100)
            .expect("fetch all");
        assert_eq!(all.len(), 3, "expected [burst1, thinking, burst2]");
    }

    #[test]
    fn upsert_finish_subscription_replaces_existing_pair_atomically_without_orphans() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();

        // Repeated local registrations for the same `(caller, child, None)` with fresh UUIDs
        // (matching `FinishSubscriptionManager::register`) must atomically replace older rows.
        for idx in 1..=4u32 {
            store
                .upsert_finish_subscription(&StoredFinishSubscription {
                    id: format!("fs_local_{idx}"),
                    caller_agent_id: "ag_caller".into(),
                    child_agent_id: "ag_peer".into(),
                    target_host_id: if idx == 3 { Some("   ".into()) } else { None },
                    require_parent_owner: false,
                    delivered_perm_ids: Vec::new(),
                    created_at: now + chrono::Duration::seconds(idx as i64),
                    min_settled_seq: Some(idx as u64 * 10),
                })
                .expect("upsert local sub");
        }

        // Distinct pair on same caller (different child) and remote host must coexist cleanly.
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_other_child".into(),
                caller_agent_id: "ag_caller".into(),
                child_agent_id: "ag_other".into(),
                target_host_id: None,
                require_parent_owner: true,
                delivered_perm_ids: Vec::new(),
                created_at: now + chrono::Duration::seconds(10),
                min_settled_seq: None,
            })
            .expect("upsert other child");
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_remote_1".into(),
                caller_agent_id: "ag_caller".into(),
                child_agent_id: "ag_peer".into(),
                target_host_id: Some("host_remote".into()),
                require_parent_owner: true,
                delivered_perm_ids: Vec::new(),
                created_at: now + chrono::Duration::seconds(11),
                min_settled_seq: Some(11),
            })
            .expect("upsert remote 1");
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_remote_2".into(),
                caller_agent_id: "ag_caller".into(),
                child_agent_id: "ag_peer".into(),
                target_host_id: Some("host_remote".into()),
                require_parent_owner: true,
                delivered_perm_ids: Vec::new(),
                created_at: now + chrono::Duration::seconds(12),
                min_settled_seq: Some(12),
            })
            .expect("upsert remote 2");

        let caller_subs = store
            .list_finish_subscriptions_for_caller("ag_caller")
            .expect("list caller subs");
        let ids: Vec<&str> = caller_subs.iter().map(|s| s.id.as_str()).collect();
        assert_eq!(
            ids,
            vec!["fs_local_4", "fs_other_child", "fs_remote_2"],
            "upsert_finish_subscription must leave strictly 1 row per (caller, child, host) pair"
        );
        assert_eq!(caller_subs[0].target_host_id, None);
        assert_eq!(
            store.list_finish_subscriptions().expect("list all").len(),
            3
        );

        // Deleting the latest active IDs must clear `has_finish_subscriptions_for_caller` completely.
        store
            .delete_finish_subscription("fs_local_4")
            .expect("delete local 4");
        store
            .delete_finish_subscription("fs_other_child")
            .expect("delete other");
        store
            .delete_finish_subscription("fs_remote_2")
            .expect("delete remote 2");
        assert!(
            !store
                .has_finish_subscriptions_for_caller("ag_caller")
                .expect("has subs"),
            "deleting active subscriptions must leave zero orphaned rows"
        );
    }
}
