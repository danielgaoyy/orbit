//! SQLite schema creation, safe idempotent column migrations, and startup hardening.

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Mutex;

use chrono::{DateTime, Utc};
use orbit_protocol::TimelinePayload;
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};

use crate::{
    OrbitStore, ReadPool, StoreError, StoredTurnFrameGap, artifacts, audit_chain, goals, guardian,
    im_channels, memory, orchestration, parse_ts_opt, permission_rules, push, search, secrets,
    side_question, timers, triggers, usage, workflows, workspace_sync,
};

/// Per-table column name cache used during startup migrations so `PRAGMA table_info(<table>)`
/// is executed at most once per table and genuine SQLite errors are never swallowed.
pub(crate) struct ColumnCache {
    tables: HashMap<String, HashSet<String>>,
}

impl ColumnCache {
    pub(crate) fn new() -> Self {
        Self {
            tables: HashMap::new(),
        }
    }

    pub(crate) fn has_column(
        &mut self,
        conn: &Connection,
        table: &str,
        column: &str,
    ) -> Result<bool, StoreError> {
        let table_key = table.to_ascii_lowercase();
        if !self.tables.contains_key(&table_key) {
            let sql = format!("PRAGMA table_info({table})");
            let mut stmt = conn.prepare(&sql)?;
            let mut rows = stmt.query([])?;
            let mut cols = HashSet::new();
            while let Some(row) = rows.next()? {
                let name: String = row.get(1)?;
                cols.insert(name.to_ascii_lowercase());
            }
            self.tables.insert(table_key.clone(), cols);
        }
        Ok(self
            .tables
            .get(&table_key)
            .is_some_and(|cols| cols.contains(&column.to_ascii_lowercase())))
    }

    /// Idempotently add a column only if absent, propagating genuine SQLite errors instead of
    /// silently swallowing `ALTER TABLE` failures.
    pub(crate) fn ensure_column(
        &mut self,
        conn: &Connection,
        table: &str,
        column: &str,
        column_def: &str,
    ) -> Result<bool, StoreError> {
        if self.has_column(conn, table, column)? {
            return Ok(false);
        }
        let alter_sql = format!("ALTER TABLE {table} ADD COLUMN {column} {column_def}");
        conn.execute(&alter_sql, [])?;
        let table_key = table.to_ascii_lowercase();
        if let Some(cols) = self.tables.get_mut(&table_key) {
            cols.insert(column.to_ascii_lowercase());
        }
        Ok(true)
    }

    pub(crate) fn invalidate_table(&mut self, table: &str) {
        self.tables.remove(&table.to_ascii_lowercase());
    }
}

fn install_cloud_dirty_triggers(conn: &Connection) -> Result<(), StoreError> {
    for table in [
        "client_hosts",
        "client_thread_prefs",
        "client_projects",
        "client_kv",
    ] {
        for event in ["INSERT", "UPDATE", "DELETE"] {
            let row = if event == "DELETE" { "OLD" } else { "NEW" };
            let filter = if table == "client_kv" {
                format!(
                    "WHEN {row}.key IN ('cloud_sync_prefs_v1','client_ui_prefs_v2','project_order','primary_router_selection','cloud_sync_fleet_network_v1')"
                )
            } else {
                String::new()
            };
            // Always recreate `client_kv` triggers so upgraded SQLite databases immediately pick up
            // newly tracked keys (such as `client_ui_prefs_v2`).
            let drop_stmt = if table == "client_kv" {
                format!("DROP TRIGGER IF EXISTS dirty_{table}_{event}; ")
            } else {
                String::new()
            };
            conn.execute_batch(&format!(
                "{drop_stmt}CREATE TRIGGER IF NOT EXISTS dirty_{table}_{event}
                AFTER {event} ON {table} {filter} BEGIN
                INSERT INTO client_kv(key,value_json,updated_at_ms) VALUES('cloud_sync_dirty','true',CAST(strftime('%s','now') AS INTEGER)*1000)
                ON CONFLICT(key) DO UPDATE SET value_json='true', updated_at_ms=MAX(updated_at_ms+1,excluded.updated_at_ms);
                END;"
            ))?;
        }
    }
    Ok(())
}

#[cfg(any(unix, windows))]
pub(crate) fn is_under_orbit_home(dir: &Path) -> bool {
    if let Ok(explicit) = std::env::var("ORBIT_HOME") {
        let trimmed = explicit.trim();
        if !trimmed.is_empty() && dir.starts_with(Path::new(trimmed)) {
            return true;
        }
    }
    if let Some(home) = std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" })
        .filter(|v| !v.is_empty())
        .map(std::path::PathBuf::from)
        && dir.starts_with(home.join(".orbit"))
    {
        return true;
    }
    dir.file_name().is_some_and(|n| n == ".orbit")
}

#[cfg(unix)]
pub(crate) fn harden_sqlite_parent_and_precreate(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
        && is_under_orbit_home(parent)
    {
        std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))?;
    }
    if !path.exists() {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true).mode(0o600);
        match opts.open(path) {
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e),
        }
    }
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
}

#[cfg(unix)]
pub(crate) fn harden_sqlite_db_and_sidecars(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;

    let perms = std::fs::Permissions::from_mode(0o600);
    if path.exists() {
        std::fs::set_permissions(path, perms.clone())?;
    }
    for suffix in ["-wal", "-shm"] {
        let mut sidecar = path.as_os_str().to_os_string();
        sidecar.push(suffix);
        let sidecar_path = std::path::PathBuf::from(sidecar);
        if sidecar_path.exists() {
            std::fs::set_permissions(&sidecar_path, perms.clone())?;
        }
    }
    Ok(())
}

#[cfg(windows)]
fn sqlite_sidecar_paths(path: &Path) -> Vec<std::path::PathBuf> {
    ["-wal", "-shm", "-journal"]
        .into_iter()
        .map(|suffix| {
            let mut name = path.as_os_str().to_owned();
            name.push(suffix);
            std::path::PathBuf::from(name)
        })
        .collect()
}

#[cfg(windows)]
pub(crate) fn harden_sqlite_parent_and_precreate_batched(
    path: &Path,
    created_parent: bool,
) -> std::io::Result<()> {
    orbit_shim::reject_if_symlink(path)?;
    let parent_to_harden = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty() && (created_parent || is_under_orbit_home(p)));
    let existed = path.try_exists()?;
    let mut parent_already_hardened = false;
    if !existed {
        // Harden any eligible parent BEFORE creating a missing database file so a permissive
        // inheritable parent ACL can never expose an initial file handle to another principal.
        if let Some(parent) = parent_to_harden {
            orbit_shim::harden_private_dir(parent)?;
            parent_already_hardened = true;
        }
        match std::fs::File::create_new(path) {
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e),
        }
    }

    let mut existing_sidecars = Vec::new();
    for sidecar in sqlite_sidecar_paths(path) {
        orbit_shim::reject_if_symlink(&sidecar)?;
        if sidecar.try_exists()? {
            existing_sidecars.push(sidecar);
        }
    }

    let mut batch: Vec<(&Path, bool)> = Vec::with_capacity(2 + existing_sidecars.len());
    if let Some(parent) = parent_to_harden
        && !parent_already_hardened
    {
        batch.push((parent, true));
    }
    batch.push((path, false));
    for sidecar in &existing_sidecars {
        batch.push((sidecar.as_path(), false));
    }
    orbit_shim::harden_private_paths(&batch)
}

#[cfg(windows)]
pub(crate) fn harden_sqlite_post_open_sidecars(path: &Path) -> std::io::Result<()> {
    // Unconditionally batch-harden all existing SQLite sidecars after `init_connection` so any
    // sidecar created or replaced during WAL initialization / recovery gets a protected DACL.
    let mut sidecars = Vec::new();
    for sidecar in sqlite_sidecar_paths(path) {
        orbit_shim::reject_if_symlink(&sidecar)?;
        if sidecar.try_exists()? {
            sidecars.push(sidecar);
        }
    }
    if sidecars.is_empty() {
        return Ok(());
    }
    let batch: Vec<(&Path, bool)> = sidecars.iter().map(|p| (p.as_path(), false)).collect();
    orbit_shim::harden_private_paths(&batch)
}

impl OrbitStore {
    pub(crate) fn init_connection(
        mut conn: Connection,
        key: Option<[u8; 32]>,
        db_path: Option<std::path::PathBuf>,
        exclusive_lock: Option<crate::OrbitDbLock>,
        read_pool_size: usize,
        cache_size_kib: i64,
    ) -> Result<Self, StoreError> {
        let cache_size_kib = cache_size_kib.clamp(512, 64_000);
        conn.busy_timeout(std::time::Duration::from_millis(5000))?;
        let mmap_bytes = if db_path.is_some() {
            crate::SQLITE_MMAP_SIZE_BYTES
        } else {
            0
        };
        conn.execute_batch(&format!(
            "PRAGMA cache_size = -{cache_size_kib};
             PRAGMA auto_vacuum = INCREMENTAL;
             PRAGMA mmap_size = {mmap_bytes};"
        ))?;
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA foreign_keys = ON;
            PRAGMA wal_autocheckpoint = 4000;
            PRAGMA journal_size_limit = 16777216;
            PRAGMA temp_store = MEMORY;

            CREATE TABLE IF NOT EXISTS client_pending_outbox (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                host_id TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                created_at_ms INTEGER NOT NULL,
                attempts INTEGER NOT NULL DEFAULT 0,
                last_error TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_outbox_host_id ON client_pending_outbox(host_id,id);
            CREATE TABLE IF NOT EXISTS workspaces (
                workspace_id TEXT PRIMARY KEY,
                title        TEXT NOT NULL,
                cwd          TEXT NOT NULL,
                git_branch   TEXT,
                is_worktree  INTEGER NOT NULL DEFAULT 0,
                updated_at   TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS agents (
                agent_id        TEXT PRIMARY KEY,
                workspace_id    TEXT NOT NULL REFERENCES workspaces(workspace_id) ON DELETE CASCADE,
                cwd             TEXT NOT NULL,
                title           TEXT NOT NULL,
                provider_json   TEXT NOT NULL,
                model           TEXT,
                effort_json     TEXT,
                mode_json       TEXT NOT NULL,
                status_json     TEXT NOT NULL,
                parent_agent_id TEXT,
                persistence_ref TEXT,
                latest_seq      INTEGER NOT NULL DEFAULT 0,
                timeline_epoch  INTEGER NOT NULL DEFAULT 0,
                created_at      TEXT NOT NULL,
                updated_at      TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS timeline_events (
                seq                   INTEGER PRIMARY KEY AUTOINCREMENT,
                epoch                 INTEGER NOT NULL,
                agent_id              TEXT NOT NULL REFERENCES agents(agent_id) ON DELETE CASCADE,
                turn_id               TEXT,
                timestamp             TEXT NOT NULL,
                payload_json          TEXT NOT NULL,
                event_type            TEXT,
                coalesce_key          TEXT,
                source_shim_seq       INTEGER NOT NULL DEFAULT 0,
                source_shim_gen       TEXT NOT NULL DEFAULT '',
                first_source_shim_seq INTEGER NOT NULL DEFAULT 0
            );

            CREATE INDEX IF NOT EXISTS idx_timeline_agent_seq
                ON timeline_events(agent_id, seq);

            CREATE TABLE IF NOT EXISTS turn_checkpoints (
                agent_id   TEXT NOT NULL REFERENCES agents(agent_id) ON DELETE CASCADE,
                prompt_seq INTEGER NOT NULL,
                turn_id    TEXT,
                tree_oid   TEXT NOT NULL,
                created_at TEXT NOT NULL,
                PRIMARY KEY (agent_id, prompt_seq)
            );

            CREATE TABLE IF NOT EXISTS terminals (
                terminal_id TEXT PRIMARY KEY,
                cwd         TEXT NOT NULL,
                title       TEXT NOT NULL,
                cols        INTEGER NOT NULL,
                rows        INTEGER NOT NULL,
                created_at  TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS client_hosts (
                host_id               TEXT PRIMARY KEY,
                display_name          TEXT NOT NULL,
                daemon_pubkey_b64     TEXT NOT NULL,
                direct_endpoints_json TEXT NOT NULL,
                relay_url             TEXT,
                pairing_secret        TEXT NOT NULL DEFAULT '',
                mesh_participate      INTEGER NOT NULL DEFAULT 1,
                meta_json             TEXT,
                updated_at            TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS client_projects (
                project_id       TEXT PRIMARY KEY,
                host_id          TEXT NOT NULL,
                name             TEXT NOT NULL,
                directories_json TEXT NOT NULL,
                updated_at_ms    INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS client_replica_workspaces (
                host_id      TEXT NOT NULL,
                workspace_id TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (host_id, workspace_id)
            );

            CREATE TABLE IF NOT EXISTS client_replica_agents (
                host_id      TEXT NOT NULL,
                agent_id     TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (host_id, agent_id)
            );

            CREATE TABLE IF NOT EXISTS client_replica_events (
                host_id      TEXT NOT NULL DEFAULT '',
                agent_id     TEXT NOT NULL,
                seq          INTEGER NOT NULL,
                epoch        INTEGER NOT NULL,
                turn_id      TEXT,
                timestamp    TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                event_type   TEXT,
                coalesce_key TEXT,
                PRIMARY KEY (host_id, agent_id, seq)
            );

            CREATE TABLE IF NOT EXISTS client_replica_cursors (
                host_id        TEXT NOT NULL DEFAULT '',
                agent_id       TEXT NOT NULL,
                contiguous_seq INTEGER NOT NULL DEFAULT 0,
                has_older      INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (host_id, agent_id)
            );

            CREATE TABLE IF NOT EXISTS client_thread_prefs (
                host_id       TEXT NOT NULL,
                agent_id      TEXT NOT NULL,
                seen_seq      INTEGER NOT NULL DEFAULT 0,
                is_pinned     INTEGER NOT NULL DEFAULT 0,
                pinned_order  INTEGER NOT NULL DEFAULT 0,
                updated_at_ms INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (host_id, agent_id)
            );

            CREATE TABLE IF NOT EXISTS agent_queued_prompts (
                queue_id       TEXT PRIMARY KEY,
                agent_id       TEXT NOT NULL,
                sort_order     INTEGER NOT NULL,
                wire_prompt    TEXT NOT NULL,
                display_prompt TEXT NOT NULL,
                badges_json    TEXT NOT NULL DEFAULT '[]',
                created_at     TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_agent_queued_prompts_agent
                ON agent_queued_prompts (agent_id, sort_order);

            CREATE TABLE IF NOT EXISTS composer_drafts (
                draft_key     TEXT PRIMARY KEY,
                draft_json    TEXT NOT NULL,
                updated_at_ms INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS pending_prompt_dispatches (
                agent_id             TEXT NOT NULL,
                message_id           TEXT NOT NULL,
                queue_id             TEXT,
                turn_id              TEXT NOT NULL,
                visible_text         TEXT NOT NULL,
                badges_json          TEXT NOT NULL DEFAULT '[]',
                tree_oid             TEXT,
                state                TEXT NOT NULL DEFAULT 'pending',
                created_at           TEXT NOT NULL,
                shim_generation_id   TEXT NOT NULL DEFAULT '',
                shim_instance_id     TEXT NOT NULL DEFAULT '',
                prepared_at_shim_seq INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (agent_id, message_id)
            );

            CREATE TABLE IF NOT EXISTS pending_turn_replay_checkpoints (
                agent_id              TEXT NOT NULL,
                message_id            TEXT NOT NULL,
                turn_id               TEXT NOT NULL,
                committed_spill_count INTEGER NOT NULL DEFAULT 0,
                committed_byte_offset INTEGER NOT NULL DEFAULT 0,
                required_spill_count  INTEGER NOT NULL DEFAULT 0,
                state                 TEXT NOT NULL DEFAULT 'replaying',
                PRIMARY KEY (agent_id, message_id)
            );

            CREATE TABLE IF NOT EXISTS pending_turn_replay_tail (
                agent_id        TEXT NOT NULL,
                message_id      TEXT NOT NULL,
                spill_index     INTEGER NOT NULL,
                seq             INTEGER NOT NULL,
                expected_gen    INTEGER NOT NULL,
                payload_json    TEXT NOT NULL,
                source_shim_seq INTEGER NOT NULL DEFAULT 0,
                source_shim_gen TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (agent_id, message_id, spill_index)
            );

            CREATE TABLE IF NOT EXISTS driver_deferred_prompts (
                agent_id         TEXT NOT NULL,
                message_id       TEXT NOT NULL,
                turn_id          TEXT NOT NULL,
                priority_kind    TEXT NOT NULL,
                prompt_text      TEXT NOT NULL,
                origin_json      TEXT NOT NULL DEFAULT '\"human\"',
                behavior_json    TEXT NOT NULL DEFAULT '\"steer\"',
                message_ids_json TEXT NOT NULL DEFAULT '[]',
                state            TEXT NOT NULL DEFAULT 'queued',
                seq_order        INTEGER NOT NULL,
                created_at       TEXT NOT NULL,
                PRIMARY KEY (agent_id, message_id)
            );

            CREATE INDEX IF NOT EXISTS idx_driver_deferred_prompts_agent
                ON driver_deferred_prompts (agent_id, state, seq_order);

            CREATE TABLE IF NOT EXISTS pending_permission_requests (
                agent_id              TEXT NOT NULL,
                request_id            TEXT NOT NULL,
                shim_generation_id    TEXT NOT NULL DEFAULT '',
                source_shim_seq       INTEGER NOT NULL DEFAULT 0,
                turn_id               TEXT,
                provider_rpc_id_json  TEXT NOT NULL DEFAULT 'null',
                provider_routing_json TEXT NOT NULL DEFAULT '{}',
                summary_json          TEXT NOT NULL,
                created_at            TEXT NOT NULL,
                PRIMARY KEY (agent_id, request_id)
            );

            CREATE INDEX IF NOT EXISTS idx_pending_permission_requests_agent
                ON pending_permission_requests (agent_id, created_at);

            CREATE TABLE IF NOT EXISTS unrecovered_turn_frame_gaps (
                agent_id                    TEXT NOT NULL,
                turn_id                     TEXT NOT NULL,
                shim_generation_id          TEXT NOT NULL DEFAULT '',
                shim_instance_id            TEXT NOT NULL DEFAULT '',
                gap_start_seq               INTEGER NOT NULL,
                gap_end_seq                 INTEGER NOT NULL,
                reason                      TEXT NOT NULL DEFAULT '',
                expected_frame_sha256       TEXT NOT NULL DEFAULT '',
                rejected_frame_sha256       TEXT NOT NULL DEFAULT '',
                reconcile_after_shim_seq    INTEGER NOT NULL DEFAULT 0,
                confirmed_open_segment_json TEXT,
                created_at                  TEXT NOT NULL,
                PRIMARY KEY (agent_id, turn_id, gap_start_seq, gap_end_seq)
            );

            CREATE INDEX IF NOT EXISTS idx_unrecovered_turn_frame_gaps_agent
                ON unrecovered_turn_frame_gaps (agent_id, turn_id);

            CREATE TABLE IF NOT EXISTS resolved_permission_requests (
                agent_id              TEXT NOT NULL,
                request_id            TEXT NOT NULL,
                shim_generation_id    TEXT NOT NULL DEFAULT '',
                source_shim_seq       INTEGER NOT NULL DEFAULT 0,
                turn_id               TEXT,
                provider_rpc_id_json  TEXT NOT NULL DEFAULT 'null',
                decision              TEXT NOT NULL DEFAULT '',
                resolved_at           TEXT NOT NULL,
                PRIMARY KEY (agent_id, request_id)
            );

            CREATE INDEX IF NOT EXISTS idx_resolved_permission_requests_agent_gen
                ON resolved_permission_requests (agent_id, shim_generation_id, source_shim_seq);

            CREATE TABLE IF NOT EXISTS ambiguous_legacy_segments (
                agent_id              TEXT NOT NULL,
                item_id               TEXT NOT NULL,
                turn_id               TEXT,
                confirmed_cursor      INTEGER NOT NULL DEFAULT 0,
                earliest_buffered_seq INTEGER NOT NULL DEFAULT 0,
                created_at            TEXT NOT NULL,
                PRIMARY KEY (agent_id, item_id)
            );

            CREATE TABLE IF NOT EXISTS shim_rpc_bindings (
                agent_id             TEXT NOT NULL,
                shim_generation_id   TEXT NOT NULL,
                shim_instance_id     TEXT NOT NULL DEFAULT '',
                rpc_key              TEXT NOT NULL,
                rpc_id_num           INTEGER NOT NULL DEFAULT 0,
                kind                 TEXT NOT NULL,
                turn_id              TEXT NOT NULL DEFAULT '',
                method               TEXT NOT NULL DEFAULT '',
                resolved_at_shim_seq INTEGER NOT NULL DEFAULT 0,
                created_at           TEXT NOT NULL,
                PRIMARY KEY (agent_id, shim_generation_id, shim_instance_id, rpc_key)
            );

            CREATE INDEX IF NOT EXISTS idx_shim_rpc_bindings_lookup
                ON shim_rpc_bindings (agent_id, shim_generation_id, shim_instance_id, kind);

            CREATE TABLE IF NOT EXISTS shim_rpc_id_watermarks (
                agent_id           TEXT NOT NULL,
                shim_generation_id TEXT NOT NULL,
                shim_instance_id   TEXT NOT NULL DEFAULT '',
                next_rpc_id        INTEGER NOT NULL,
                updated_at         TEXT NOT NULL,
                PRIMARY KEY (agent_id, shim_generation_id, shim_instance_id)
            );

            CREATE TABLE IF NOT EXISTS shim_control_operations (
                op_id                TEXT NOT NULL,
                sub_index            INTEGER NOT NULL DEFAULT 0,
                agent_id             TEXT NOT NULL,
                shim_generation_id   TEXT NOT NULL,
                shim_instance_id     TEXT NOT NULL DEFAULT '',
                rpc_key              TEXT NOT NULL,
                rpc_id_num           INTEGER NOT NULL DEFAULT 0,
                op_seq               INTEGER NOT NULL DEFAULT 0,
                method               TEXT NOT NULL DEFAULT '',
                target_field         TEXT NOT NULL DEFAULT '',
                target_value         TEXT NOT NULL DEFAULT '',
                request_payload      TEXT NOT NULL DEFAULT '',
                status                  TEXT NOT NULL DEFAULT 'reserved',
                error_message           TEXT NOT NULL DEFAULT '',
                resolved_at_shim_seq    INTEGER NOT NULL DEFAULT 0,
                shim_response_reclaimed INTEGER NOT NULL DEFAULT 0,
                created_at              TEXT NOT NULL,
                updated_at              TEXT NOT NULL,
                PRIMARY KEY (op_id, sub_index)
            );

            CREATE TABLE IF NOT EXISTS agent_field_versions (
                agent_id     TEXT NOT NULL,
                field        TEXT NOT NULL,
                version      INTEGER NOT NULL DEFAULT 0,
                updated_at   TEXT NOT NULL,
                source_op_id TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (agent_id, field)
            );

            CREATE INDEX IF NOT EXISTS idx_shim_control_ops_agent_rpc
                ON shim_control_operations (agent_id, shim_generation_id, shim_instance_id, rpc_key);

            CREATE INDEX IF NOT EXISTS idx_shim_control_ops_agent_status
                ON shim_control_operations (agent_id, status);

            CREATE TABLE IF NOT EXISTS turn_lifecycle (
                agent_id            TEXT NOT NULL,
                turn_id             TEXT NOT NULL,
                shim_generation_id  TEXT NOT NULL DEFAULT '',
                provider_turn_id    TEXT NOT NULL DEFAULT '',
                state               TEXT NOT NULL,
                started_at_ms       INTEGER NOT NULL,
                started_shim_seq    INTEGER NOT NULL DEFAULT 0,
                foreground_since_ms INTEGER NOT NULL,
                ended_at_ms         INTEGER,
                ended_shim_seq      INTEGER,
                end_reason          TEXT,
                PRIMARY KEY (agent_id, turn_id)
            );

            CREATE INDEX IF NOT EXISTS idx_turn_lifecycle_agent_state
                ON turn_lifecycle (agent_id, state);

            CREATE TABLE IF NOT EXISTS provider_bg_tasks (
                agent_id      TEXT NOT NULL,
                call_id       TEXT NOT NULL,
                task_id       TEXT NOT NULL DEFAULT '',
                owner_turn_id TEXT NOT NULL DEFAULT '',
                kind          TEXT NOT NULL DEFAULT 'background_task',
                label         TEXT NOT NULL DEFAULT '',
                started_at_ms INTEGER NOT NULL,
                ended_at_ms   INTEGER,
                PRIMARY KEY (agent_id, call_id)
            );

            CREATE INDEX IF NOT EXISTS idx_provider_bg_tasks_agent_open
                ON provider_bg_tasks (agent_id, ended_at_ms);
            ",
        )?;
        let mut cols = ColumnCache::new();
        // Non-destructive forward-compatible column migrations checked via cached `PRAGMA table_info`
        // (never swallowing genuine SQLite errors like SQLITE_BUSY or corruption).
        for (table, col, col_def) in [
            (
                "turn_lifecycle",
                "provider_turn_id",
                "TEXT NOT NULL DEFAULT ''",
            ),
            ("provider_bg_tasks", "task_id", "TEXT NOT NULL DEFAULT ''"),
            (
                "pending_turn_replay_checkpoints",
                "state",
                "TEXT NOT NULL DEFAULT 'replaying'",
            ),
            (
                "pending_turn_replay_checkpoints",
                "required_spill_count",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "pending_prompt_dispatches",
                "shim_generation_id",
                "TEXT NOT NULL DEFAULT ''",
            ),
            (
                "pending_prompt_dispatches",
                "shim_instance_id",
                "TEXT NOT NULL DEFAULT ''",
            ),
            (
                "pending_prompt_dispatches",
                "prepared_at_shim_seq",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "pending_turn_replay_tail",
                "source_shim_seq",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "pending_turn_replay_tail",
                "source_shim_gen",
                "TEXT NOT NULL DEFAULT ''",
            ),
            (
                "shim_control_operations",
                "op_seq",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "shim_control_operations",
                "shim_response_reclaimed",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "agent_field_versions",
                "source_op_id",
                "TEXT NOT NULL DEFAULT ''",
            ),
            ("agents", "effort_json", "TEXT"),
            ("agents", "timeline_epoch", "INTEGER NOT NULL DEFAULT 0"),
            ("client_hosts", "meta_json", "TEXT"),
            ("timeline_events", "event_type", "TEXT"),
            ("timeline_events", "coalesce_key", "TEXT"),
            ("client_replica_events", "event_type", "TEXT"),
            ("client_replica_events", "coalesce_key", "TEXT"),
            (
                "client_replica_cursors",
                "has_older",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "unrecovered_turn_frame_gaps",
                "expected_frame_sha256",
                "TEXT NOT NULL DEFAULT ''",
            ),
            (
                "unrecovered_turn_frame_gaps",
                "rejected_frame_sha256",
                "TEXT NOT NULL DEFAULT ''",
            ),
            (
                "unrecovered_turn_frame_gaps",
                "reconcile_after_shim_seq",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "unrecovered_turn_frame_gaps",
                "confirmed_open_segment_json",
                "TEXT",
            ),
        ] {
            cols.ensure_column(&conn, table, col, col_def)?;
        }
        // R31-01 / R31-03: Backfill legacy pre-R30 conflict gap rows whose `reason` already
        // encodes `journal_sha256=` / `live_sha256=` into structured columns, and strip any stale
        // authoritative digest accidentally left inside `rejected_frame_sha256`.
        let has_any_gap_rows: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM unrecovered_turn_frame_gaps LIMIT 1)",
            [],
            |r| r.get::<_, i64>(0),
        )? != 0;
        if has_any_gap_rows {
            let legacy_gap_rows: Vec<(String, String, i64, i64, String, String, String)> = {
                let mut stmt = conn.prepare(
                    "SELECT agent_id, turn_id, gap_start_seq, gap_end_seq, reason,
                            COALESCE(expected_frame_sha256, ''),
                            COALESCE(rejected_frame_sha256, '')
                     FROM unrecovered_turn_frame_gaps
                     WHERE (COALESCE(expected_frame_sha256, '') = '' AND COALESCE(rejected_frame_sha256, '') = '' AND LOWER(reason) LIKE '%conflict%')
                        OR (COALESCE(expected_frame_sha256, '') != '' AND COALESCE(rejected_frame_sha256, '') != '')",
                )?;
                let rows = stmt.query_map([], |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                })?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            for (ag_id, t_id, gs, ge, reason, cur_exp, cur_rej) in legacy_gap_rows {
                let (new_exp, new_rej) = if cur_exp.trim().is_empty() && cur_rej.trim().is_empty() {
                    let (p_exp, p_rej) =
                        StoredTurnFrameGap::parse_legacy_conflict_digests_from_reason(&reason);
                    (p_exp.unwrap_or_default(), p_rej.unwrap_or_default())
                } else {
                    let cleaned = Self::filter_out_authoritative_digest(&cur_rej, cur_exp.trim());
                    (cur_exp.clone(), cleaned)
                };
                if new_exp != cur_exp || new_rej != cur_rej {
                    conn.execute(
                        "UPDATE unrecovered_turn_frame_gaps
                         SET expected_frame_sha256 = ?1, rejected_frame_sha256 = ?2
                         WHERE agent_id = ?3 AND turn_id = ?4 AND gap_start_seq = ?5 AND gap_end_seq = ?6",
                        params![new_exp, new_rej, ag_id, t_id, gs, ge],
                    )?;
                }
            }
        }
        // One-time schema v2 migration: self-heal legacy pre-v0.2.4 client replica caches once
        let user_ver: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if user_ver < 2 {
            conn.execute(
                "DELETE FROM client_replica_events
                 WHERE agent_id IN (
                     SELECT DISTINCT agent_id FROM client_replica_events
                     WHERE payload_json LIKE '%\"agy_msg_default\"%'
                        OR payload_json LIKE '%\"agy_thought_default\"%'
                 )",
                [],
            )?;
            conn.execute_batch("PRAGMA user_version = 2;")?;
        }
        orchestration::migrate_orchestration_schema(&conn, &mut cols)?;
        workspace_sync::migrate_sync_and_mission_schema(&conn, &mut cols)?;
        let post_orch_ver: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if post_orch_ver < 4 {
            conn.execute_batch(
                "
                BEGIN IMMEDIATE;

                UPDATE timeline_events
                SET event_type = json_extract(payload_json, '$.type'),
                    coalesce_key = CASE
                        WHEN json_extract(payload_json, '$.type') IN ('assistant_message', 'assistant_thinking')
                             AND COALESCE(json_extract(payload_json, '$.item_id'), '') != ''
                            THEN 'item_id:' || json_extract(payload_json, '$.item_id')
                        WHEN json_extract(payload_json, '$.type') = 'tool_call'
                             AND COALESCE(json_extract(payload_json, '$.call_id'), '') != ''
                            THEN 'call_id:' || json_extract(payload_json, '$.call_id')
                        ELSE NULL
                    END
                WHERE event_type IS NULL AND json_valid(payload_json);

                UPDATE client_replica_events
                SET event_type = json_extract(payload_json, '$.type'),
                    coalesce_key = CASE
                        WHEN json_extract(payload_json, '$.type') IN ('assistant_message', 'assistant_thinking')
                             AND COALESCE(json_extract(payload_json, '$.item_id'), '') != ''
                            THEN 'item_id:' || json_extract(payload_json, '$.item_id')
                        WHEN json_extract(payload_json, '$.type') = 'tool_call'
                             AND COALESCE(json_extract(payload_json, '$.call_id'), '') != ''
                            THEN 'call_id:' || json_extract(payload_json, '$.call_id')
                        ELSE NULL
                    END
                WHERE event_type IS NULL AND json_valid(payload_json);

                PRAGMA user_version = 4;

                COMMIT;
                ",
            )?;
        }
        let post_v4_ver: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if post_v4_ver < 5 {
            // One-time schema v5 migration: reset only `client_replica_cursors` while preserving
            // all cached `client_replica_events` so previously gapped threads self-heal via a
            // single silent `since_seq = 0` catchup pass without losing 0ms instant open.
            conn.execute_batch(
                "
                BEGIN IMMEDIATE;
                DELETE FROM client_replica_cursors;
                PRAGMA user_version = 5;
                COMMIT;
                ",
            )?;
        }
        // Ensure `client_replica_agents(agent_id)` is indexed BEFORE rebuilding legacy replica tables
        // so the correlated host lookup avoids O(events * agents) scans on pre-v6 upgraded DBs.
        conn.execute_batch(
            "CREATE INDEX IF NOT EXISTS idx_replica_agents_agent_id
                 ON client_replica_agents(agent_id);",
        )?;
        // Idempotent multi-host table rebuild for pre-existing DBs whose `client_replica_events`
        // or `client_replica_cursors` lacked `host_id` in their PRIMARY KEY. Preserves exact
        // `rowid` values on `client_replica_events` so `client_timeline_fts.rowid` remains aligned.
        migrate_client_replica_host_id_tables(&mut conn, &mut cols)?;

        conn.execute_batch(
            "
            CREATE INDEX IF NOT EXISTS idx_timeline_agent_type_seq
                ON timeline_events(agent_id, event_type, seq);
            CREATE INDEX IF NOT EXISTS idx_timeline_agent_coalesce_seq
                ON timeline_events(agent_id, coalesce_key, seq);
            CREATE INDEX IF NOT EXISTS idx_replica_host_agent_type_seq
                ON client_replica_events(host_id, agent_id, event_type, seq);
            CREATE INDEX IF NOT EXISTS idx_replica_host_agent_coalesce_seq
                ON client_replica_events(host_id, agent_id, coalesce_key, seq);
            CREATE INDEX IF NOT EXISTS idx_replica_agent_seq
                ON client_replica_events(agent_id, seq);
            CREATE INDEX IF NOT EXISTS idx_replica_agent_type_seq
                ON client_replica_events(agent_id, event_type, seq);
            CREATE INDEX IF NOT EXISTS idx_replica_agent_coalesce_seq
                ON client_replica_events(agent_id, coalesce_key, seq);
            CREATE INDEX IF NOT EXISTS idx_replica_cursors_agent_id
                ON client_replica_cursors(agent_id);
            CREATE INDEX IF NOT EXISTS idx_client_projects_host_id
                ON client_projects(host_id);
            CREATE INDEX IF NOT EXISTS idx_agents_workspace_id
                ON agents(workspace_id);
            CREATE INDEX IF NOT EXISTS idx_agents_parent_agent_id
                ON agents(parent_agent_id);
            CREATE INDEX IF NOT EXISTS idx_workspaces_cwd
                ON workspaces(cwd);
            CREATE INDEX IF NOT EXISTS idx_schedules_status_next_run
                ON schedules(status, next_run_at);
            ",
        )?;
        search::migrate_fts5_schema(&mut conn)?;
        memory::migrate(&conn)?;
        // Idempotent Wave 2 column migrations checked via cached `PRAGMA table_info` (NO `PRAGMA user_version` bump)
        for (table, col, col_type) in [
            ("agents", "forked_from_agent_id", "TEXT"),
            ("agents", "forked_at_seq", "INTEGER"),
            ("agents", "fast_mode", "INTEGER NOT NULL DEFAULT 0"),
            ("agents", "acp_agent_id", "TEXT"),
            (
                "agents",
                "shim_cursor_generation",
                "TEXT NOT NULL DEFAULT ''",
            ),
            ("agents", "shim_instance_id", "TEXT NOT NULL DEFAULT ''"),
            ("agents", "last_human_prompt_at", "TEXT"),
            ("client_replica_agents", "forked_from_agent_id", "TEXT"),
            ("client_replica_agents", "forked_at_seq", "INTEGER"),
            (
                "client_replica_agents",
                "fast_mode",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            ("client_replica_agents", "acp_agent_id", "TEXT"),
            ("client_replica_agents", "last_human_prompt_at", "TEXT"),
            ("agent_profiles", "fast_mode", "INTEGER NOT NULL DEFAULT 0"),
            ("agent_profiles", "acp_agent_id", "TEXT"),
            ("client_hosts", "pairing_secret", "TEXT NOT NULL DEFAULT ''"),
            (
                "timeline_events",
                "source_shim_seq",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "timeline_events",
                "source_shim_gen",
                "TEXT NOT NULL DEFAULT ''",
            ),
            (
                "timeline_events",
                "first_source_shim_seq",
                "INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "shim_control_operations",
                "request_payload",
                "TEXT NOT NULL DEFAULT ''",
            ),
            (
                "client_hosts",
                "mesh_participate",
                "INTEGER NOT NULL DEFAULT 1",
            ),
        ] {
            cols.ensure_column(&conn, table, col, col_type)?;
        }
        // Indexes that depend on migrated `event_type`, `source_shim_gen`, `source_shim_seq`,
        // and `op_seq` columns MUST run after column migrations complete.
        conn.execute_batch(
            "
            CREATE INDEX IF NOT EXISTS idx_timeline_agent_shim_source
                ON timeline_events (agent_id, source_shim_gen, source_shim_seq, event_type);
            CREATE INDEX IF NOT EXISTS idx_timeline_events_unseq_open_assistant
                ON timeline_events (agent_id, event_type, source_shim_seq, seq)
                WHERE event_type = 'assistant_message'
                  AND source_shim_seq = 0
                  AND json_extract(payload_json, '$.streaming') = 1;
            CREATE INDEX IF NOT EXISTS idx_shim_control_ops_legacy_op_seq
                ON shim_control_operations (op_seq)
                WHERE op_seq <= 0;
            ",
        )?;
        // R41-03 / R42-02: Deterministic positive monotonic `op_seq` backfill for upgraded pre-R40
        // databases where legacy rows migrated with `op_seq = 0`. Runs after Wave 2 column
        // migrations so `agents.effort_json` and `agents.fast_mode` are guaranteed present when
        // verifying field provenance.
        let has_legacy_zero_op_seq: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM shim_control_operations WHERE op_seq <= 0)",
            [],
            |r| r.get::<_, i64>(0),
        )? != 0;
        if has_legacy_zero_op_seq {
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let legacy_rows: Vec<(String, i64)> = {
                let mut stmt = tx.prepare(
                    "WITH inst_order AS (
                         SELECT agent_id, shim_generation_id, shim_instance_id,
                                MIN(rowid) AS first_inst_rowid
                         FROM shim_control_operations
                         WHERE op_seq <= 0
                         GROUP BY agent_id, shim_generation_id, shim_instance_id
                     )
                     SELECT o.op_id, o.sub_index
                     FROM shim_control_operations o
                     JOIN inst_order io
                       ON o.agent_id = io.agent_id
                      AND o.shim_generation_id = io.shim_generation_id
                      AND o.shim_instance_id = io.shim_instance_id
                     WHERE o.op_seq <= 0
                     ORDER BY io.first_inst_rowid ASC,
                              o.rpc_id_num ASC,
                              o.sub_index ASC,
                              o.rowid ASC",
                )?;
                let mut out = Vec::new();
                let mut rows = stmt.query([])?;
                while let Some(row) = rows.next()? {
                    out.push((row.get::<_, String>(0)?, row.get::<_, i64>(1)?));
                }
                out
            };
            if !legacy_rows.is_empty() {
                let shift = legacy_rows.len() as i64;
                // Snapshot pre-migration `op_seq > 0` applied maxima and existing field versions
                // BEFORE renumbering so provenance decisions are exact.
                let mut pre_pos_applied: HashMap<(String, String), i64> = HashMap::new();
                {
                    let mut stmt = tx.prepare(
                        "SELECT agent_id, target_field, MAX(op_seq)
                         FROM shim_control_operations
                         WHERE op_seq > 0 AND status = 'applied' AND target_field != ''
                         GROUP BY agent_id, target_field",
                    )?;
                    let mut rows = stmt.query([])?;
                    while let Some(row) = rows.next()? {
                        pre_pos_applied.insert(
                            (row.get::<_, String>(0)?, row.get::<_, String>(1)?),
                            row.get::<_, i64>(2)?,
                        );
                    }
                }
                let existing_versions: Vec<(String, String, i64, String, String)> = {
                    let mut stmt = tx.prepare(
                        "SELECT agent_id, field, version, updated_at, source_op_id
                         FROM agent_field_versions
                         WHERE version > 0",
                    )?;
                    let mut out = Vec::new();
                    let mut rows = stmt.query([])?;
                    while let Some(row) = rows.next()? {
                        out.push((
                            row.get::<_, String>(0)?,
                            row.get::<_, String>(1)?,
                            row.get::<_, i64>(2)?,
                            row.get::<_, String>(3)?,
                            row.get::<_, String>(4)?,
                        ));
                    }
                    out
                };

                tx.execute(
                    "UPDATE shim_control_operations SET op_seq = op_seq + ?1 WHERE op_seq > 0",
                    params![shift],
                )?;
                for (idx, (op_id, sub_index)) in legacy_rows.iter().enumerate() {
                    let seq = (idx as i64) + 1;
                    tx.execute(
                        "UPDATE shim_control_operations
                         SET op_seq = ?1
                         WHERE op_id = ?2 AND sub_index = ?3",
                        params![seq, op_id, sub_index],
                    )?;
                }

                struct LegacyAppliedFieldInfo {
                    max_seq: i64,
                    op_ids: std::collections::HashSet<String>,
                    applied_ops: Vec<(String, String, String)>,
                }
                let mut legacy_applied: HashMap<(String, String), LegacyAppliedFieldInfo> =
                    HashMap::new();
                {
                    let mut stmt = tx.prepare(
                        "SELECT agent_id, target_field, op_id, op_seq, target_value, updated_at
                         FROM shim_control_operations
                         WHERE op_seq BETWEEN 1 AND ?1
                           AND status = 'applied'
                           AND target_field != ''
                         ORDER BY op_seq ASC",
                    )?;
                    let mut rows = stmt.query(params![shift])?;
                    while let Some(row) = rows.next()? {
                        let aid: String = row.get(0)?;
                        let field: String = row.get(1)?;
                        let op_id: String = row.get(2)?;
                        let seq: i64 = row.get(3)?;
                        let val: String = row.get(4)?;
                        let upd: String = row.get(5)?;
                        let entry = legacy_applied.entry((aid, field)).or_insert_with(|| {
                            LegacyAppliedFieldInfo {
                                max_seq: seq,
                                op_ids: std::collections::HashSet::new(),
                                applied_ops: Vec::new(),
                            }
                        });
                        entry.op_ids.insert(op_id.clone());
                        if seq >= entry.max_seq {
                            entry.max_seq = seq;
                        }
                        entry.applied_ops.push((op_id, val, upd));
                    }
                }

                for (aid, field, old_ver, ver_updated_at, source_op_id) in existing_versions {
                    let key = (aid.clone(), field.clone());
                    let (new_ver, new_source_op_id) =
                        if let Some(&old_max_pos) = pre_pos_applied.get(&key) {
                            // Case A: Pre-migration positive `op_seq` applied rows exist for this
                            // field; preserve ordering relative to shifted positive ops.
                            (old_ver.max(old_max_pos) + shift, source_op_id)
                        } else if let Some(info) = legacy_applied.get(&key) {
                            // Case B (`R42-02` / `R43-01` / `R44-01`): Legacy applied op(s) exist
                            // for this field. NEVER compare globally allocated `old_ver` against a
                            // single field's applied-row count (writes on other fields or agents
                            // legitimately advance the global sequence). When explicit
                            // `source_op_id` is absent (pre-R42 schema or local write), ONLY map
                            // back to `info.max_seq` when ALL field-scoped provenance witnesses
                            // match simultaneously:
                            //   1. No pre-existing `op_seq > 0` applied op for `(aid, field)`
                            //   2. `old_ver > 0` and an applied legacy op for `(aid, field)` has
                            //      exact RFC3339 timestamp equality `ver_updated_at ==
                            //      op.updated_at` (same transaction that wrote both rows; strictly
                            //      monotonic +1ns per-field transaction timestamps guarantee any
                            //      subsequent local write—including same-value re-selection—or any
                            //      mismatched replay timestamp fails equality!)
                            //   3. `agents.<field>` equals that matched op's `target_value`
                            // Any ambiguity fails safe by preserving `old_ver + shift > shift`.
                            let matched_legacy_op = if !source_op_id.is_empty() {
                                info.op_ids
                                    .contains(&source_op_id)
                                    .then(|| source_op_id.clone())
                            } else if old_ver > 0 && !ver_updated_at.trim().is_empty() {
                                let mut found: Option<String> = None;
                                for (op_id, target_val, op_upd) in info.applied_ops.iter().rev() {
                                    if Self::rfc3339_exact_eq(&ver_updated_at, op_upd)
                                        && Self::agent_current_field_matches_target_tx(
                                            &tx, &aid, &field, target_val,
                                        )?
                                    {
                                        found = Some(op_id.clone());
                                        break;
                                    }
                                }
                                found
                            } else {
                                None
                            };
                            if let Some(matched_op_id) = matched_legacy_op {
                                (info.max_seq, matched_op_id)
                            } else {
                                (old_ver + shift, source_op_id)
                            }
                        } else {
                            // Case C: Pure local write with no applied control ops; shift above
                            // all backfilled legacy rows so older pending ops never regress it.
                            (old_ver + shift, source_op_id)
                        };
                    tx.execute(
                        "UPDATE agent_field_versions
                         SET version = ?1, source_op_id = ?2
                         WHERE agent_id = ?3 AND field = ?4",
                        params![new_ver, new_source_op_id, aid, field],
                    )?;
                }

                let now_str = Utc::now().to_rfc3339();
                let mut applied_maxes: HashMap<(String, String), (i64, String)> = HashMap::new();
                {
                    let mut stmt = tx.prepare(
                        "SELECT agent_id, target_field, op_id, op_seq
                         FROM shim_control_operations
                         WHERE status = 'applied' AND target_field != ''
                         ORDER BY op_seq ASC",
                    )?;
                    let mut rows = stmt.query([])?;
                    while let Some(row) = rows.next()? {
                        let aid: String = row.get(0)?;
                        let field: String = row.get(1)?;
                        let op_id: String = row.get(2)?;
                        let seq: i64 = row.get(3)?;
                        applied_maxes.insert((aid, field), (seq, op_id));
                    }
                }
                for ((aid, field), (max_seq, op_id)) in applied_maxes {
                    Self::advance_agent_field_version_tx(
                        &tx, &aid, &field, max_seq, &now_str, &op_id,
                    )?;
                }
            }
            tx.commit()?;
        }
        backfill_last_human_prompt_at(&mut conn)?;
        artifacts::migrate_artifacts_schema(&conn)?;
        usage::migrate_usage_schema(&conn)?;
        timers::migrate_conditional_timers_schema(&conn)?;
        guardian::migrate_guardian_schema(&conn)?;
        permission_rules::migrate_permission_rules_schema(&conn)?;
        goals::migrate_goals_schema(&conn)?;
        side_question::migrate_side_question_schema(&conn)?;
        triggers::migrate_event_triggers_schema(&conn)?;
        workflows::migrate_workflows_schema(&conn)?;
        im_channels::migrate_im_channels_schema(&conn)?;
        push::migrate_push_schema(&conn)?;
        conn.execute_batch(audit_chain::SCHEMA)?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS spend_budget_alerts(period TEXT PRIMARY KEY)",
        )?;
        let secrets = secrets::SecretEnvelope(key.map(zeroize::Zeroizing::new));
        secrets.initialize(&mut conn)?;
        install_cloud_dirty_triggers(&conn)?;
        let _ = conn.execute_batch("PRAGMA shrink_memory;");
        let read_pool = match db_path.as_deref() {
            Some(p) if p != Path::new(":memory:") => Some(ReadPool::open_with_config(
                p,
                read_pool_size,
                cache_size_kib,
            )?),
            _ => None,
        };
        let control_handoff_io_lock = crate::shared_control_handoff_io_lock(db_path.as_deref());
        Ok(Self {
            audit_identity: Default::default(),
            secrets,
            conn: Mutex::new(conn),
            read_pool,
            db_path,
            control_handoff_io_lock,
            usage_write_rev: std::sync::atomic::AtomicU64::new(0),
            _exclusive_lock: exclusive_lock,
        })
    }
}

/// Idempotently migrate legacy `client_replica_events` and `client_replica_cursors` tables whose
/// PRIMARY KEY lacked `host_id` so multi-host colliding `agent_id`s never overwrite or delete each
/// other's replica events or cursors. Preserves exact `rowid` values on `client_replica_events` so
/// pre-existing `client_timeline_fts.rowid` mappings remain intact.
fn migrate_client_replica_host_id_tables(
    conn: &mut Connection,
    cols: &mut ColumnCache,
) -> Result<(), StoreError> {
    if !cols.has_column(conn, "client_replica_events", "host_id")? {
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch(
            "
            CREATE TABLE client_replica_events_v2 (
                host_id      TEXT NOT NULL DEFAULT '',
                agent_id     TEXT NOT NULL,
                seq          INTEGER NOT NULL,
                epoch        INTEGER NOT NULL,
                turn_id      TEXT,
                timestamp    TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                event_type   TEXT,
                coalesce_key TEXT,
                PRIMARY KEY (host_id, agent_id, seq)
            );
            INSERT INTO client_replica_events_v2 (
                rowid, host_id, agent_id, seq, epoch, turn_id, timestamp, payload_json, event_type, coalesce_key
            )
            SELECT
                e.rowid,
                COALESCE(
                    (SELECT cra.host_id FROM client_replica_agents cra WHERE cra.agent_id = e.agent_id LIMIT 1),
                    ''
                ),
                e.agent_id,
                e.seq,
                e.epoch,
                e.turn_id,
                e.timestamp,
                e.payload_json,
                e.event_type,
                e.coalesce_key
            FROM client_replica_events e;
            DROP TABLE client_replica_events;
            ALTER TABLE client_replica_events_v2 RENAME TO client_replica_events;
            ",
        )?;
        tx.commit()?;
        cols.invalidate_table("client_replica_events");
    }

    if !cols.has_column(conn, "client_replica_cursors", "host_id")? {
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch(
            "
            CREATE TABLE client_replica_cursors_v2 (
                host_id        TEXT NOT NULL DEFAULT '',
                agent_id       TEXT NOT NULL,
                contiguous_seq INTEGER NOT NULL DEFAULT 0,
                has_older      INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (host_id, agent_id)
            );
            INSERT INTO client_replica_cursors_v2 (host_id, agent_id, contiguous_seq, has_older)
            SELECT
                COALESCE(
                    (SELECT cra.host_id FROM client_replica_agents cra WHERE cra.agent_id = c.agent_id LIMIT 1),
                    ''
                ),
                c.agent_id,
                c.contiguous_seq,
                c.has_older
            FROM client_replica_cursors c;
            DROP TABLE client_replica_cursors;
            ALTER TABLE client_replica_cursors_v2 RENAME TO client_replica_cursors;
            ",
        )?;
        tx.commit()?;
        cols.invalidate_table("client_replica_cursors");
    }

    Ok(())
}

pub(crate) fn table_has_column(
    conn: &Connection,
    table: &str,
    column: &str,
) -> Result<bool, StoreError> {
    let sql = format!("PRAGMA table_info({table})");
    let mut stmt = conn.prepare(&sql)?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let name: String = row.get(1)?;
        if name.eq_ignore_ascii_case(column) {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Idempotently add a nullable/defaulted column by inspecting `PRAGMA table_info(<table>)` first.
/// Never bumps `PRAGMA user_version` so parallel feature branches merge cleanly in any order.
pub(crate) fn ensure_table_column(
    conn: &Connection,
    table: &str,
    column: &str,
    column_def: &str,
) -> Result<(), StoreError> {
    if !table_has_column(conn, table, column)? {
        let alter_sql = format!("ALTER TABLE {table} ADD COLUMN {column} {column_def}");
        conn.execute(&alter_sql, [])?;
    }
    Ok(())
}

pub(crate) const LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY: &str = "backfill_last_human_prompt_at_v1";

/// Heuristic filter for legacy `TimelinePayload::UserPrompt` events emitted by pre-upgrade daemon
/// versions before prompt origin was persisted: excludes the built-in startup auto-resume text
/// (`default_resume_prompt()` = `"Resume working."`), synthetic plan-approval follow-up texts,
/// empty prompts, and the first (`initial_prompt`) entry on subagents / background automations.
///
/// Limitation: custom user-configured `resume_prompt` strings or legacy MCP-originated prompts
/// that used arbitrary text cannot be distinguished retroactively without an origin column; those
/// sessions still stabilize immediately on the next genuine human prompt.
fn is_legacy_synthetic_user_prompt(
    payload_json: &str,
    is_first_prompt_for_agent: bool,
    is_automated_or_subagent: bool,
) -> bool {
    if is_automated_or_subagent && is_first_prompt_for_agent {
        return true;
    }
    let Ok(TimelinePayload::UserPrompt { text, .. }) =
        serde_json::from_str::<TimelinePayload>(payload_json)
    else {
        return true;
    };
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return true;
    }
    matches!(
        trimmed,
        "Resume working."
            | "Approved edited plan and started build."
            | "Approved plan and started build."
            | "Requested plan changes using edited draft."
            | "Requested changes to the plan."
    ) || trimmed.starts_with("Approved edited plan and started build: ")
        || trimmed.starts_with("Approved plan and started build: ")
        || trimmed.starts_with("Requested plan changes (with edits): ")
        || trimmed.starts_with("Requested changes to the plan: ")
        || trimmed.starts_with("Requested plan changes: ")
}

/// One-time migration backfill for pre-existing sessions: restores `agents.last_human_prompt_at`
/// from the latest non-synthetic persisted `timeline_events (event_type = 'user_prompt')` or
/// pending `agent_queued_prompts` timestamp. Sessions with no qualifying human prompts remain
/// `NULL` (so clients fall back to immutable `created_at` instead of jumping with `updated_at`).
///
/// Gated by `host_kv` so post-upgrade sessions intentionally left `NULL` (e.g., automated or
/// system-resumed sessions) are never retroactively stamped on future daemon restarts.
fn backfill_last_human_prompt_at(conn: &mut Connection) -> Result<(), StoreError> {
    let already_done: Option<String> = conn
        .query_row(
            "SELECT value_json FROM host_kv WHERE key = ?1",
            params![LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY],
            |r| r.get(0),
        )
        .optional()?;
    if already_done.is_some() {
        return Ok(());
    }

    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut max_by_agent: HashMap<String, DateTime<Utc>> = HashMap::new();
    let mut seen_first_prompt: HashSet<String> = HashSet::new();

    {
        let mut stmt = tx.prepare(
            "SELECT t.agent_id, t.timestamp, t.payload_json,
                    (a.background != 0 OR a.parent_agent_id IS NOT NULL) AS is_auto_or_sub
             FROM timeline_events t
             JOIN agents a ON a.agent_id = t.agent_id
             WHERE t.event_type = 'user_prompt'
             ORDER BY t.agent_id ASC, t.seq ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)? != 0,
            ))
        })?;
        for row in rows.flatten() {
            let (agent_id, ts_str, payload_json, is_auto_or_sub) = row;
            let is_first = seen_first_prompt.insert(agent_id.clone());
            if is_legacy_synthetic_user_prompt(&payload_json, is_first, is_auto_or_sub) {
                continue;
            }
            if let Some(ts) = parse_ts_opt(&ts_str) {
                max_by_agent
                    .entry(agent_id)
                    .and_modify(|cur| {
                        if ts > *cur {
                            *cur = ts;
                        }
                    })
                    .or_insert(ts);
            }
        }
    }

    {
        let mut stmt = tx.prepare("SELECT agent_id, created_at FROM agent_queued_prompts")?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        for row in rows.flatten() {
            if let Some(ts) = parse_ts_opt(&row.1) {
                max_by_agent
                    .entry(row.0)
                    .and_modify(|cur| {
                        if ts > *cur {
                            *cur = ts;
                        }
                    })
                    .or_insert(ts);
            }
        }
    }

    {
        let mut upd = tx.prepare(
            "UPDATE agents
             SET last_human_prompt_at = ?1
             WHERE agent_id = ?2 AND last_human_prompt_at IS NULL",
        )?;
        for (agent_id, ts) in max_by_agent {
            upd.execute(params![ts.to_rfc3339(), agent_id])?;
        }
    }

    let now_ms = Utc::now().timestamp_millis();
    tx.execute(
        "INSERT OR REPLACE INTO host_kv (key, value_json, updated_at_ms) VALUES (?1, '\"1\"', ?2)",
        params![LEGACY_HUMAN_PROMPT_BACKFILL_KV_KEY, now_ms],
    )?;
    tx.commit()?;
    Ok(())
}
