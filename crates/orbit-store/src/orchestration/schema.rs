//! Add orchestration tables and upgrade older databases before installing their indexes.

use crate::StoreError;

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

        CREATE TABLE IF NOT EXISTS retired_meshes (
            from_mesh_id TEXT PRIMARY KEY,
            to_mesh_id   TEXT NOT NULL,
            retired_at   TEXT NOT NULL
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
    let has_null_updated_seq: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM provider_subagent_events WHERE updated_seq IS NULL LIMIT 1)",
            [],
            |r| r.get(0),
        )
        .unwrap_or(false);
    if has_null_updated_seq {
        conn.execute_batch(
            "UPDATE provider_subagent_events SET updated_seq = seq WHERE updated_seq IS NULL;",
        )?;
    }
    let cur_ver: i64 = conn
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .unwrap_or(0);
    if cur_ver < 3 {
        conn.execute_batch("PRAGMA user_version = 3;")?;
    }
    Ok(())
}
