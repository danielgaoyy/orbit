//! Multi-device sync persistence (`read_seq`, `ManualUnread`, pinned threads, host projects & order)
//! and Mission Workspace collaboration persistence (Shared Blackboard `BOARD.md`, workspace activity
//! feed, file-conflict queries, agent moves & workspace merges).

use chrono::{DateTime, Utc};
use orbit_protocol::{
    AgentSummary, AttentionState, ClientUiPrefsState, HostProjectEntry, HostSyncState,
    KV_CLIENT_UI_PREFS_V2, WorkspaceBoardSnapshot, WorkspaceClusterSuggestion, WorkspaceEventKind,
    WorkspaceEventRecord, WorkspaceSummary,
};
use rusqlite::{OptionalExtension, params};

use crate::{
    AGENT_SELECT_COLS, OrbitStore, StoreError, WORKSPACE_SELECT_COLS,
    load_queued_prompts_for_agent, map_agent_row, map_workspace_row, parse_ts,
};

pub const LABEL_HANDLE_ALIASES: &str = "orbit.handle_aliases";
const MAX_HANDLE_ALIASES: usize = 8;

pub(crate) fn record_previous_handle_alias(
    labels: &mut std::collections::HashMap<String, String>,
    old_handle: &str,
    new_handle: &str,
) {
    let old = old_handle.trim();
    let new = new_handle.trim();
    if old.is_empty() || old.eq_ignore_ascii_case(new) {
        return;
    }
    let mut aliases = vec![old.to_string()];
    if let Some(existing) = labels.get(LABEL_HANDLE_ALIASES) {
        for raw in existing.split(',') {
            let entry = raw.trim();
            if entry.is_empty()
                || entry.eq_ignore_ascii_case(old)
                || entry.eq_ignore_ascii_case(new)
                || aliases.iter().any(|a| a.eq_ignore_ascii_case(entry))
            {
                continue;
            }
            aliases.push(entry.to_string());
            if aliases.len() >= MAX_HANDLE_ALIASES {
                break;
            }
        }
    }
    labels.insert(LABEL_HANDLE_ALIASES.to_string(), aliases.join(","));
}

fn query_agent_with_queue(
    tx: &rusqlite::Transaction<'_>,
    agent_id: &str,
) -> Result<Option<AgentSummary>, StoreError> {
    let select_sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
    let mut updated = tx
        .query_row(&select_sql, params![agent_id], map_agent_row)
        .optional()?;
    if let Some(ref mut ag) = updated {
        ag.queued_prompts = load_queued_prompts_for_agent(tx, &ag.agent_id)?;
        ag.foreground_started_at_ms =
            crate::load_foreground_started_at_ms_conn(tx, &ag.agent_id, &ag.status);
    }
    Ok(updated)
}

/// Compact context extracted from an agent's timeline for AI semantic summarization and triage.
#[derive(Debug, Clone, Default)]
pub struct AgentContextSnippet {
    pub first_user_prompt: Option<String>,
    pub latest_user_prompt: Option<String>,
    pub latest_assistant_message: Option<String>,
    pub edited_files: Vec<String>,
}

/// Options controlling atomic semantic identity updates (`set_agent_semantic_identity_with_options`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct SemanticIdentityOptions {
    pub mark_auto_named: bool,
    pub force_title: bool,
}

/// Atomic outcome of [`OrbitStore::reset_workspace_board`], returning any non-empty previous board
/// Markdown so the caller can append a timestamped archive entry to `BOARD.history.md` on disk.
#[derive(Debug, Clone)]
pub struct ResetWorkspaceBoardOutcome {
    pub previous_content: Option<String>,
    pub previous_revision: u64,
    pub board: WorkspaceBoardSnapshot,
    pub workspace: WorkspaceSummary,
}

pub const DEFAULT_BOARD_GOAL_PLACEHOLDER: &str = "Coordinate peers in this Mission Workspace.";

/// Build the canonical default Shared Blackboard Markdown for a Mission Workspace, optionally
/// including a `## Standing Notes` section when resetting a long-lived workspace.
pub fn build_clean_board_markdown(
    title: &str,
    mission_goal: Option<&str>,
    keep_notes: Option<&str>,
) -> String {
    let goal_line = mission_goal
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_BOARD_GOAL_PLACEHOLDER);
    let mut out = format!("# {title}\n\n## Goal\n{goal_line}\n");
    if let Some(notes) = keep_notes.map(str::trim).filter(|s| !s.is_empty()) {
        out.push_str(&format!("\n## Standing Notes\n{notes}\n"));
    }
    out.push_str(
        "\n## Decisions & Contracts\n- (Record shared APIs, invariants, and architectural decisions here)\n\n## Tasks\n- (Track peer ownership and status here)\n\n## Findings\n- (Record review findings and verification results here)\n",
    );
    out
}

/// Upsert a `## <section>` Markdown section inside `existing`, replacing its body if present
/// or appending a new `## <section>` block at the end if absent.
pub fn upsert_board_markdown_section(existing: &str, section_name: &str, body: &str) -> String {
    let clean_sec = section_name.trim().trim_start_matches('#').trim();
    if clean_sec.is_empty() {
        return body.to_string();
    }
    let clean_body = body.trim();
    let target_lower = clean_sec.to_ascii_lowercase();

    let lines: Vec<&str> = existing.lines().collect();
    let mut start_idx: Option<usize> = None;
    let mut end_idx: usize = lines.len();

    for (idx, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("## ") {
            let heading = rest.trim().to_ascii_lowercase();
            if start_idx.is_none() {
                if heading == target_lower {
                    start_idx = Some(idx);
                }
            } else {
                end_idx = idx;
                break;
            }
        } else if start_idx.is_some() && trimmed.starts_with("# ") {
            end_idx = idx;
            break;
        }
    }

    if let Some(start) = start_idx {
        let mut out: Vec<String> = Vec::with_capacity(lines.len() + 4);
        for l in &lines[..start] {
            out.push((*l).to_string());
        }
        out.push(format!("## {clean_sec}"));
        if !clean_body.is_empty() {
            out.push(clean_body.to_string());
        }
        if end_idx < lines.len() {
            out.push(String::new());
            for l in &lines[end_idx..] {
                out.push((*l).to_string());
            }
        }
        let mut joined = out.join("\n");
        if !joined.ends_with('\n') {
            joined.push('\n');
        }
        joined
    } else {
        let mut out = existing.trim_end().to_string();
        if !out.is_empty() {
            out.push_str("\n\n");
        }
        out.push_str(&format!("## {clean_sec}\n"));
        if !clean_body.is_empty() {
            out.push_str(clean_body);
            out.push('\n');
        }
        out
    }
}

/// Extract a non-boilerplate `## Goal` / `## Mission Goal` / `## 目标` value from `BOARD.md`.
/// Returns `Some(None)` if an explicit Goal section was cleared to empty/boilerplate,
/// `Some(Some(goal))` if a concrete goal is present, or `None` if no Goal heading exists in `raw`.
pub fn extract_goal_section_from_board(raw: &str) -> Option<Option<String>> {
    let mut in_goal = false;
    let mut goal_lines: Vec<&str> = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("## ") {
            let h = rest.trim().to_ascii_lowercase();
            if in_goal {
                break;
            }
            if h == "goal" || h == "mission goal" || rest.trim() == "目标" {
                in_goal = true;
                continue;
            }
        } else if in_goal && trimmed.starts_with("# ") {
            break;
        } else if in_goal {
            goal_lines.push(line);
        }
    }
    if !in_goal {
        return None;
    }
    let joined = goal_lines.join("\n");
    let cleaned = joined.trim().trim_start_matches(['-', '*', '•']).trim();
    if cleaned.is_empty() || cleaned.eq_ignore_ascii_case(DEFAULT_BOARD_GOAL_PLACEHOLDER) {
        Some(None)
    } else {
        Some(Some(cleaned.to_string()))
    }
}

/// Returns `true` if `content` contains substantive user/agent notes beyond the default boilerplate.
pub fn board_has_substantive_content(content: &str) -> bool {
    for line in content.lines() {
        let t = line.trim();
        if t.is_empty() || t.starts_with('#') {
            continue;
        }
        let body = t.trim_start_matches(['-', '*', '•']).trim();
        if body.is_empty() {
            continue;
        }
        let lower = body.to_ascii_lowercase();
        if lower == DEFAULT_BOARD_GOAL_PLACEHOLDER.to_ascii_lowercase()
            || lower.starts_with("(record shared apis")
            || lower.starts_with("(track peer ownership")
            || lower.starts_with("(record review findings")
        {
            continue;
        }
        return true;
    }
    false
}

pub(crate) fn migrate_sync_and_mission_schema(
    conn: &rusqlite::Connection,
    cols: &mut crate::ColumnCache,
) -> Result<(), StoreError> {
    for (table, col, col_def) in [
        ("workspaces", "mission_goal", "TEXT"),
        ("workspaces", "project_root", "TEXT"),
        ("workspaces", "board_revision", "INTEGER NOT NULL DEFAULT 0"),
        (
            "workspaces",
            "board_reset_seq",
            "INTEGER NOT NULL DEFAULT 0",
        ),
        ("workspaces", "title_locked", "INTEGER NOT NULL DEFAULT 0"),
        ("workspaces", "auto_clustered", "INTEGER NOT NULL DEFAULT 0"),
        ("workspaces", "is_curated", "INTEGER NOT NULL DEFAULT 0"),
        ("agents", "read_seq", "INTEGER NOT NULL DEFAULT 0"),
        ("agents", "is_pinned", "INTEGER NOT NULL DEFAULT 0"),
        ("agents", "pinned_order", "INTEGER NOT NULL DEFAULT 0"),
        ("agents", "handle", "TEXT"),
        ("agents", "cluster_suggestion_json", "TEXT"),
        ("agents", "task_summary", "TEXT"),
        (
            "client_projects",
            "sort_order",
            "INTEGER NOT NULL DEFAULT 0",
        ),
    ] {
        cols.ensure_column(conn, table, col, col_def)?;
    }

    conn.execute_batch(
        "
        CREATE TABLE IF NOT EXISTS host_projects (
            project_id       TEXT PRIMARY KEY,
            name             TEXT NOT NULL,
            directories_json TEXT NOT NULL,
            sort_order       INTEGER NOT NULL DEFAULT 0,
            hidden           INTEGER NOT NULL DEFAULT 0,
            updated_at_ms    INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS host_kv (
            key           TEXT PRIMARY KEY,
            value_json    TEXT NOT NULL,
            updated_at_ms INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS client_kv (
            key           TEXT PRIMARY KEY,
            value_json    TEXT NOT NULL,
            updated_at_ms INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS workspace_boards (
            workspace_id TEXT PRIMARY KEY REFERENCES workspaces(workspace_id) ON DELETE CASCADE,
            content      TEXT NOT NULL,
            revision     INTEGER NOT NULL DEFAULT 1,
            updated_by   TEXT,
            board_path   TEXT,
            updated_at   TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS workspace_events (
            seq          INTEGER PRIMARY KEY AUTOINCREMENT,
            workspace_id TEXT NOT NULL REFERENCES workspaces(workspace_id) ON DELETE CASCADE,
            agent_id     TEXT,
            agent_handle TEXT,
            kind         TEXT NOT NULL,
            summary      TEXT NOT NULL,
            file_path    TEXT,
            created_at   TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_workspace_events_ws_seq
            ON workspace_events(workspace_id, seq DESC);

        CREATE INDEX IF NOT EXISTS idx_workspace_events_ws_file
            ON workspace_events(workspace_id, file_path, created_at DESC);
        ",
    )?;
    backfill_legacy_session_tiers(conn)?;
    Ok(())
}

/// Idempotent startup backfill ensuring every legacy `agents` row carries an authoritative
/// `orbit.session_tier` label, and rescuing legacy local conversations dispatched by a
/// `PersonalRouter` that previously got hidden under `parent_agent_id = router_id`.
fn backfill_legacy_session_tiers(conn: &rusqlite::Connection) -> Result<(), StoreError> {
    let needs_backfill: bool = conn.query_row(
        "SELECT EXISTS(
             SELECT 1 FROM agents
             WHERE labels_json IS NULL OR labels_json NOT LIKE '%\"orbit.session_tier\"%'
             LIMIT 1
         )",
        [],
        |r| r.get::<_, i64>(0),
    )? != 0;
    if !needs_backfill {
        return Ok(());
    }
    type LegacyRow = (String, Option<String>, Option<String>, i32, String);
    let mut stmt = conn.prepare(
        "SELECT agent_id, parent_agent_id, parent_host_id, background, labels_json FROM agents",
    )?;
    let rows: Vec<LegacyRow> = stmt
        .query_map([], |r| {
            Ok((
                r.get(0)?,
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get::<_, Option<String>>(4)?.unwrap_or_default(),
            ))
        })?
        .collect::<Result<Vec<_>, _>>()?;

    if rows.is_empty() {
        return Ok(());
    }

    let mut router_ids = std::collections::HashSet::new();
    for (aid, _, _, _, labels_raw) in &rows {
        if let Ok(labels) =
            serde_json::from_str::<std::collections::HashMap<String, String>>(labels_raw)
            && labels
                .get(orbit_protocol::LABEL_AGENT_ROLE)
                .is_some_and(|v| {
                    orbit_protocol::AgentRole::from_slug(v)
                        == orbit_protocol::AgentRole::PersonalRouter
                })
        {
            router_ids.insert(aid.clone());
        }
    }

    for (aid, parent_id, parent_host, bg, labels_raw) in rows {
        let mut labels: std::collections::HashMap<String, String> =
            serde_json::from_str(&labels_raw).unwrap_or_default();
        if labels.contains_key(orbit_protocol::LABEL_SESSION_TIER) {
            continue;
        }
        let is_router = router_ids.contains(&aid);
        // Rescue legacy same-host sessions spawned by PersonalRouter (`parent_agent_id == router_id`)
        // so they surface as proper user-visible Conversations with `orbit.routed_by_agent`.
        if bg == 0
            && !is_router
            && parent_host.is_none()
            && let Some(ref pid) = parent_id
            && router_ids.contains(pid)
        {
            labels.insert(orbit_protocol::LABEL_ROUTED_BY_AGENT.into(), pid.clone());
            labels.insert(
                orbit_protocol::LABEL_SESSION_TIER.into(),
                orbit_protocol::SESSION_TIER_CONVERSATION.into(),
            );
            let next_json = serde_json::to_string(&labels)?;
            conn.execute(
                "UPDATE agents SET parent_agent_id = NULL, labels_json = ?1 WHERE agent_id = ?2",
                params![next_json, aid],
            )?;
            continue;
        }

        let tier = orbit_protocol::resolve_session_tier(bg != 0, parent_id.as_deref(), &labels);
        labels.insert(
            orbit_protocol::LABEL_SESSION_TIER.into(),
            tier.slug().to_string(),
        );
        let next_json = serde_json::to_string(&labels)?;
        conn.execute(
            "UPDATE agents SET labels_json = ?1 WHERE agent_id = ?2",
            params![next_json, aid],
        )?;
    }
    Ok(())
}

impl OrbitStore {
    // --- Authoritative Multi-Device Read / Unread / Pin Sync ---

    /// Advance an agent's monotonic `read_seq` cursor and clear non-permission attention flags.
    pub fn mark_agent_read_seq(
        &self,
        agent_id: &str,
        seen_seq: Option<u64>,
    ) -> Result<Option<AgentSummary>, StoreError> {
        Ok(self
            .mark_agent_read_seq_with_changed(agent_id, seen_seq)?
            .map(|(ag, _)| ag))
    }

    /// Advance an agent's monotonic `read_seq` cursor and report whether the stored row actually changed.
    /// When neither `read_seq` nor `attention_state` changes, skips the SQLite `UPDATE` completely so
    /// no WAL page is dirtied and callers can suppress redundant `AgentUpdated` broadcasts.
    pub fn mark_agent_read_seq_with_changed(
        &self,
        agent_id: &str,
        seen_seq: Option<u64>,
    ) -> Result<Option<(AgentSummary, bool)>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let row_opt: Option<(i64, i64, String)> = tx
            .query_row(
                "SELECT latest_seq, read_seq, attention_state FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        let Some((latest_seq_i64, prev_read_i64, prev_attention)) = row_opt else {
            return Ok(None);
        };
        let target_seq = seen_seq
            .map(|s| s as i64)
            .unwrap_or(latest_seq_i64)
            .max(prev_read_i64);
        let next_attention = if prev_attention == "permission" {
            "permission"
        } else if target_seq >= latest_seq_i64 || prev_attention == "manual_unread" {
            "none"
        } else {
            prev_attention.as_str()
        };
        let changed = target_seq != prev_read_i64 || next_attention != prev_attention;
        if changed {
            tx.execute(
                "UPDATE agents SET read_seq = ?1, attention_state = ?2 WHERE agent_id = ?3",
                params![target_seq, next_attention, agent_id],
            )?;
        }
        let updated = query_agent_with_queue(&tx, agent_id)?;
        if changed {
            tx.commit()?;
        }
        Ok(updated.map(|ag| (ag, changed)))
    }

    /// Explicitly mark an agent unread across all devices (`AttentionState::ManualUnread`)
    /// without regressing its monotonic `read_seq`.
    pub fn mark_agent_unread(&self, agent_id: &str) -> Result<Option<AgentSummary>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let rows = tx.execute(
            "UPDATE agents
             SET attention_state = CASE
                 WHEN attention_state = 'permission' THEN 'permission'
                 ELSE 'manual_unread'
             END
             WHERE agent_id = ?1",
            params![agent_id],
        )?;
        if rows == 0 {
            return Ok(None);
        }
        let updated = query_agent_with_queue(&tx, agent_id)?;
        tx.commit()?;
        Ok(updated)
    }

    /// Sync agent pin state and ordering across all connected devices.
    pub fn set_agent_pinned(
        &self,
        agent_id: &str,
        pinned: bool,
        pinned_order: Option<i64>,
    ) -> Result<Option<AgentSummary>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let order = if pinned {
            pinned_order.unwrap_or_else(|| Utc::now().timestamp_millis())
        } else {
            0
        };
        let rows = tx.execute(
            "UPDATE agents SET is_pinned = ?1, pinned_order = ?2 WHERE agent_id = ?3",
            params![i32::from(pinned), order, agent_id],
        )?;
        if rows == 0 {
            return Ok(None);
        }
        let updated = query_agent_with_queue(&tx, agent_id)?;
        tx.commit()?;
        Ok(updated)
    }

    /// Update an agent's workspace-local collaborative handle (e.g. `lead`, `reviewer`),
    /// preserving any previous handle in `labels["orbit.handle_aliases"]`.
    pub fn set_agent_handle(
        &self,
        agent_id: &str,
        handle: Option<&str>,
    ) -> Result<Option<AgentSummary>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let row_opt: Option<(Option<String>, String)> = tx
            .query_row(
                "SELECT handle, labels_json FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((old_handle, labels_json)) = row_opt else {
            return Ok(None);
        };
        let clean = handle
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        let mut labels: std::collections::HashMap<String, String> =
            serde_json::from_str(&labels_json).unwrap_or_default();
        if let (Some(old), Some(new)) = (old_handle.as_deref(), clean.as_deref()) {
            record_previous_handle_alias(&mut labels, old, new);
        }
        let next_labels_json = serde_json::to_string(&labels)?;
        tx.execute(
            "UPDATE agents SET handle = ?1, labels_json = ?2, updated_at = ?3 WHERE agent_id = ?4",
            params![clean, next_labels_json, Utc::now().to_rfc3339(), agent_id],
        )?;
        let updated = query_agent_with_queue(&tx, agent_id)?;
        tx.commit()?;
        Ok(updated)
    }

    /// Persist or clear an auto-clustering recommendation / reversible auto-group banner.
    pub fn set_agent_cluster_suggestion(
        &self,
        agent_id: &str,
        suggestion: Option<&WorkspaceClusterSuggestion>,
    ) -> Result<Option<AgentSummary>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let json = suggestion.map(serde_json::to_string).transpose()?;
        let rows = tx.execute(
            "UPDATE agents SET cluster_suggestion_json = ?1 WHERE agent_id = ?2",
            params![json, agent_id],
        )?;
        if rows == 0 {
            return Ok(None);
        }
        let updated = query_agent_with_queue(&tx, agent_id)?;
        tx.commit()?;
        Ok(updated)
    }

    /// Move an agent into another Mission Workspace (updating `workspace_id`, `updated_at`).
    pub fn move_agent_to_workspace(
        &self,
        agent_id: &str,
        target_workspace_id: &str,
        clear_suggestion: bool,
    ) -> Result<Option<AgentSummary>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now = Utc::now().to_rfc3339();
        let rows = if clear_suggestion {
            tx.execute(
                "UPDATE agents
                 SET workspace_id = ?1, cluster_suggestion_json = NULL, updated_at = ?2
                 WHERE agent_id = ?3",
                params![target_workspace_id, now, agent_id],
            )?
        } else {
            tx.execute(
                "UPDATE agents
                 SET workspace_id = ?1, updated_at = ?2
                 WHERE agent_id = ?3",
                params![target_workspace_id, now, agent_id],
            )?
        };
        if rows == 0 {
            return Ok(None);
        }
        tx.execute(
            "UPDATE workspaces SET updated_at = ?1 WHERE workspace_id = ?2",
            params![now, target_workspace_id],
        )?;
        let updated = query_agent_with_queue(&tx, agent_id)?;
        tx.commit()?;
        Ok(updated)
    }

    /// Merge all agents and workspace events from `source_workspace_id` into `target_workspace_id`,
    /// then soft-archive `source_workspace_id`. Returns the number of agents moved.
    pub fn merge_workspaces(
        &self,
        source_workspace_id: &str,
        target_workspace_id: &str,
    ) -> Result<usize, StoreError> {
        if source_workspace_id == target_workspace_id {
            return Ok(0);
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now = Utc::now().to_rfc3339();
        let moved = tx.execute(
            "UPDATE agents
             SET workspace_id = ?1, cluster_suggestion_json = NULL, updated_at = ?2
             WHERE workspace_id = ?3",
            params![target_workspace_id, now, source_workspace_id],
        )?;
        tx.execute(
            "UPDATE workspace_events SET workspace_id = ?1 WHERE workspace_id = ?2",
            params![target_workspace_id, source_workspace_id],
        )?;
        tx.execute(
            "UPDATE workspaces SET archived_at = ?1, updated_at = ?1 WHERE workspace_id = ?2",
            params![now, source_workspace_id],
        )?;
        tx.execute(
            "UPDATE workspaces SET is_curated = 1, updated_at = ?1 WHERE workspace_id = ?2",
            params![now, target_workspace_id],
        )?;
        tx.commit()?;
        Ok(moved)
    }

    /// Explicitly mark a workspace as curated (`true`) or unclassified (`false`).
    pub fn set_workspace_curated(
        &self,
        workspace_id: &str,
        is_curated: bool,
    ) -> Result<Option<WorkspaceSummary>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now = Utc::now().to_rfc3339();
        tx.execute(
            "UPDATE workspaces SET is_curated = ?1, updated_at = ?2 WHERE workspace_id = ?3",
            params![i32::from(is_curated), now, workspace_id],
        )?;
        let select_sql =
            format!("SELECT {WORKSPACE_SELECT_COLS} FROM workspaces WHERE workspace_id = ?1");
        let updated = tx
            .query_row(&select_sql, params![workspace_id], map_workspace_row)
            .optional()?;
        tx.commit()?;
        Ok(updated)
    }

    /// Apply AI-derived semantic handle, title, and/or live `task_summary` while strictly
    /// respecting user locks (`labels["orbit.handle_locked"] == "1"` and `labels["orbit.title_locked"] == "1"`).
    pub fn set_agent_semantic_identity(
        &self,
        agent_id: &str,
        handle: Option<&str>,
        title: Option<&str>,
        task_summary: Option<&str>,
    ) -> Result<Option<AgentSummary>, StoreError> {
        self.set_agent_semantic_identity_with_options(
            agent_id,
            handle,
            title,
            task_summary,
            SemanticIdentityOptions::default(),
        )
    }

    /// Atomically apply AI-derived semantic handle, title, and/or live `task_summary` inside a
    /// single SQLite transaction using a targeted `UPDATE` (never touching `status_json`,
    /// `archived_at`, `attention_state`, `is_pinned`, or other concurrent lifecycle columns).
    pub fn set_agent_semantic_identity_with_options(
        &self,
        agent_id: &str,
        handle: Option<&str>,
        title: Option<&str>,
        task_summary: Option<&str>,
        options: SemanticIdentityOptions,
    ) -> Result<Option<AgentSummary>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let row_opt: Option<(Option<String>, String, Option<String>, String)> = tx
            .query_row(
                "SELECT handle, title, task_summary, labels_json FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let Some((mut cur_handle, mut cur_title, mut cur_summary, labels_json)) = row_opt else {
            return Ok(None);
        };
        let mut labels: std::collections::HashMap<String, String> =
            serde_json::from_str(&labels_json).unwrap_or_default();

        let handle_locked = labels
            .get("orbit.handle_locked")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        let title_locked = labels
            .get("orbit.title_locked")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);

        let mut changed = false;
        if !handle_locked
            && let Some(h) = handle.map(str::trim).filter(|s| !s.is_empty())
            && cur_handle.as_deref() != Some(h)
        {
            if let Some(ref old) = cur_handle {
                record_previous_handle_alias(&mut labels, old, h);
            }
            cur_handle = Some(h.to_string());
            changed = true;
        }
        if (options.force_title || !title_locked)
            && let Some(t) = title.map(str::trim).filter(|s| !s.is_empty())
            && cur_title != t
        {
            cur_title = t.to_string();
            changed = true;
        }
        if let Some(ts) = task_summary.map(str::trim).filter(|s| !s.is_empty())
            && cur_summary.as_deref() != Some(ts)
        {
            cur_summary = Some(ts.to_string());
            changed = true;
        }
        if options.mark_auto_named
            && labels.get("orbit.auto_named").map(String::as_str) != Some("1")
        {
            labels.insert("orbit.auto_named".into(), "1".into());
            changed = true;
        }
        if changed {
            let next_labels_json = serde_json::to_string(&labels)?;
            tx.execute(
                "UPDATE agents
                 SET handle = ?1,
                     title = ?2,
                     task_summary = ?3,
                     labels_json = ?4,
                     updated_at = ?5
                 WHERE agent_id = ?6",
                params![
                    cur_handle,
                    cur_title,
                    cur_summary,
                    next_labels_json,
                    Utc::now().to_rfc3339(),
                    agent_id,
                ],
            )?;
        }
        let updated = query_agent_with_queue(&tx, agent_id)?;
        if changed {
            tx.commit()?;
        }
        Ok(updated)
    }

    /// Extract a compact conversation context snippet (first user prompt, latest user prompt,
    /// latest assistant reply, and recently edited file paths) for fast AI summarization & triage.
    pub fn agent_context_snippet(&self, agent_id: &str) -> Result<AgentContextSnippet, StoreError> {
        let conn = self.read_conn()?;
        let mut snippet = AgentContextSnippet::default();

        // First user prompt (or incoming direct agent_message for agent-spawned workspace peers)
        if let Ok(Some(raw)) = conn
            .query_row(
                "SELECT payload_json FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'user_prompt'
                 ORDER BY seq ASC LIMIT 1",
                params![agent_id],
                |r| r.get::<_, String>(0),
            )
            .optional()
            && let Ok(orbit_protocol::TimelinePayload::UserPrompt { text, .. }) =
                serde_json::from_str::<orbit_protocol::TimelinePayload>(&raw)
        {
            snippet.first_user_prompt = Some(text);
        }
        if snippet.first_user_prompt.is_none()
            && let Ok(mut stmt) = conn.prepare(
                "SELECT payload_json FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'agent_message'
                 ORDER BY seq ASC LIMIT 8",
            )
            && let Ok(rows) = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
        {
            for raw in rows.flatten() {
                if let Ok(orbit_protocol::TimelinePayload::AgentMessage { text, .. }) =
                    serde_json::from_str::<orbit_protocol::TimelinePayload>(&raw)
                {
                    let trimmed = text.trim();
                    if !trimmed.is_empty()
                        && !trimmed.starts_with("<orbit-fleet-state")
                        && !trimmed.starts_with("<orbit-fleet-delta")
                    {
                        snippet.first_user_prompt = Some(text);
                        break;
                    }
                }
            }
        }

        // Latest user prompt (falling back to latest direct agent_message if no user_prompt exists)
        if let Ok(Some(raw)) = conn
            .query_row(
                "SELECT payload_json FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'user_prompt'
                 ORDER BY seq DESC LIMIT 1",
                params![agent_id],
                |r| r.get::<_, String>(0),
            )
            .optional()
            && let Ok(orbit_protocol::TimelinePayload::UserPrompt { text, .. }) =
                serde_json::from_str::<orbit_protocol::TimelinePayload>(&raw)
        {
            snippet.latest_user_prompt = Some(text);
        }
        if snippet.latest_user_prompt.is_none()
            && let Ok(mut stmt) = conn.prepare(
                "SELECT payload_json FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'agent_message'
                 ORDER BY seq DESC LIMIT 8",
            )
            && let Ok(rows) = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
        {
            for raw in rows.flatten() {
                if let Ok(orbit_protocol::TimelinePayload::AgentMessage { text, .. }) =
                    serde_json::from_str::<orbit_protocol::TimelinePayload>(&raw)
                {
                    let trimmed = text.trim();
                    if !trimmed.is_empty()
                        && !trimmed.starts_with("<orbit-fleet-state")
                        && !trimmed.starts_with("<orbit-fleet-delta")
                    {
                        snippet.latest_user_prompt = Some(text);
                        break;
                    }
                }
            }
        }

        // Latest assistant reply
        if let Ok(Some(raw)) = conn
            .query_row(
                "SELECT payload_json FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'assistant_message'
                 ORDER BY seq DESC LIMIT 1",
                params![agent_id],
                |r| r.get::<_, String>(0),
            )
            .optional()
            && let Ok(orbit_protocol::TimelinePayload::AssistantMessage { text, .. }) =
                serde_json::from_str::<orbit_protocol::TimelinePayload>(&raw)
        {
            snippet.latest_assistant_message = Some(text);
        }

        // Recently edited files (deduplicated, up to 8)
        if let Ok(mut stmt) = conn.prepare(
            "SELECT payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'tool_call'
             ORDER BY seq DESC LIMIT 40",
        ) && let Ok(rows) = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
        {
            let mut seen = std::collections::HashSet::new();
            for raw in rows.flatten() {
                if let Ok(orbit_protocol::TimelinePayload::ToolCall {
                    detail: orbit_protocol::ToolCallDetail::FileEdit { path, .. },
                    ..
                }) = serde_json::from_str::<orbit_protocol::TimelinePayload>(&raw)
                    && !path.trim().is_empty()
                    && seen.insert(path.clone())
                {
                    snippet.edited_files.push(path);
                    if snippet.edited_files.len() >= 8 {
                        break;
                    }
                }
            }
        }

        Ok(snippet)
    }

    /// Update Mission Workspace title, goal, and optional `title_locked` flag.
    /// When `mission_goal` is supplied and a `workspace_boards` row already exists, its `## Goal`
    /// section is updated atomically inside the same SQLite transaction so DB and `BOARD.md` never diverge.
    pub fn update_workspace_goal(
        &self,
        workspace_id: &str,
        title: Option<&str>,
        mission_goal: Option<&str>,
        title_locked: Option<bool>,
        auto_clustered: Option<bool>,
    ) -> Result<Option<WorkspaceSummary>, StoreError> {
        let (ws, _) = self.update_workspace_goal_and_board(
            workspace_id,
            title,
            mission_goal,
            title_locked,
            auto_clustered,
        )?;
        Ok(ws)
    }

    /// Atomically update `workspaces.{title, mission_goal}` and synchronize any persisted
    /// `workspace_boards` row's `## Goal` section in the same transaction, returning both updated snapshots.
    pub fn update_workspace_goal_and_board(
        &self,
        workspace_id: &str,
        title: Option<&str>,
        mission_goal: Option<&str>,
        title_locked: Option<bool>,
        auto_clustered: Option<bool>,
    ) -> Result<(Option<WorkspaceSummary>, Option<WorkspaceBoardSnapshot>), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now = Utc::now();
        let now_str = now.to_rfc3339();
        if let Some(t) = title.map(str::trim).filter(|s| !s.is_empty()) {
            tx.execute(
                "UPDATE workspaces SET title = ?1, is_curated = 1, updated_at = ?2 WHERE workspace_id = ?3",
                params![t, now_str, workspace_id],
            )?;
        }
        let mut synced_board: Option<WorkspaceBoardSnapshot> = None;
        if let Some(g) = mission_goal {
            let clean = g.trim();
            let val = (!clean.is_empty()).then_some(clean);
            tx.execute(
                "UPDATE workspaces SET mission_goal = ?1, is_curated = 1, updated_at = ?2 WHERE workspace_id = ?3",
                params![val, now_str, workspace_id],
            )?;
            // Keep persisted `workspace_boards` `## Goal` section in lockstep when a board row exists.
            type BoardRow = (String, i64, Option<String>, Option<String>);
            let board_row: Option<BoardRow> = tx
                .query_row(
                    "SELECT content, revision, updated_by, board_path
                     FROM workspace_boards WHERE workspace_id = ?1",
                    params![workspace_id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .optional()?;
            if let Some((cur_content, cur_rev, cur_by, cur_path)) = board_row {
                let goal_body = val.unwrap_or(DEFAULT_BOARD_GOAL_PLACEHOLDER);
                let next_content = upsert_board_markdown_section(&cur_content, "Goal", goal_body);
                if next_content != cur_content {
                    let next_rev = cur_rev.max(0).saturating_add(1);
                    tx.execute(
                        "UPDATE workspace_boards
                         SET content = ?1, revision = ?2, updated_at = ?3
                         WHERE workspace_id = ?4",
                        params![next_content, next_rev, now_str, workspace_id],
                    )?;
                    tx.execute(
                        "UPDATE workspaces SET board_revision = ?1, updated_at = ?2 WHERE workspace_id = ?3",
                        params![next_rev, now_str, workspace_id],
                    )?;
                    synced_board = Some(WorkspaceBoardSnapshot {
                        workspace_id: workspace_id.to_string(),
                        content: next_content,
                        revision: next_rev as u64,
                        updated_by: cur_by,
                        updated_at: now,
                        board_path: cur_path,
                    });
                }
            }
        }
        if let Some(locked) = title_locked {
            tx.execute(
                "UPDATE workspaces SET title_locked = ?1 WHERE workspace_id = ?2",
                params![i32::from(locked), workspace_id],
            )?;
        }
        if let Some(ac) = auto_clustered {
            tx.execute(
                "UPDATE workspaces SET auto_clustered = ?1 WHERE workspace_id = ?2",
                params![i32::from(ac), workspace_id],
            )?;
        }
        let select_sql =
            format!("SELECT {WORKSPACE_SELECT_COLS} FROM workspaces WHERE workspace_id = ?1");
        let updated = tx
            .query_row(&select_sql, params![workspace_id], map_workspace_row)
            .optional()?;
        tx.commit()?;
        Ok((updated, synced_board))
    }

    // --- Host-Authoritative Projects & Ordering Sync ---

    const KV_DELETED_HOST_PROJECTS: &'static str = "deleted_host_projects";
    const MAX_DELETED_HOST_PROJECTS: usize = 512;

    fn load_deleted_host_projects_conn(
        conn: &rusqlite::Connection,
    ) -> Result<(std::collections::BTreeMap<String, i64>, i64), StoreError> {
        let row: Option<(String, i64)> = conn
            .query_row(
                "SELECT value_json, updated_at_ms FROM host_kv WHERE key = ?1",
                params![Self::KV_DELETED_HOST_PROJECTS],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        match row {
            Some((raw, ts)) => Ok((serde_json::from_str(&raw).unwrap_or_default(), ts)),
            None => Ok((std::collections::BTreeMap::new(), 0)),
        }
    }

    fn save_deleted_host_projects_conn(
        conn: &rusqlite::Connection,
        deleted: &mut std::collections::BTreeMap<String, i64>,
        updated_at_ms: i64,
    ) -> Result<(), StoreError> {
        if deleted.len() > Self::MAX_DELETED_HOST_PROJECTS {
            let mut by_ts: Vec<(String, i64)> =
                deleted.iter().map(|(k, &v)| (k.clone(), v)).collect();
            by_ts.sort_by(|a, b| a.1.cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
            let excess = by_ts.len().saturating_sub(Self::MAX_DELETED_HOST_PROJECTS);
            for (old_key, _) in by_ts.into_iter().take(excess) {
                deleted.remove(&old_key);
            }
        }
        let raw_json = serde_json::to_string(deleted)?;
        let max_ts = deleted
            .values()
            .copied()
            .max()
            .unwrap_or(0)
            .max(updated_at_ms);
        conn.execute(
            "INSERT INTO host_kv (key, value_json, updated_at_ms)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = MAX(host_kv.updated_at_ms, excluded.updated_at_ms)",
            params![Self::KV_DELETED_HOST_PROJECTS, raw_json, max_ts],
        )?;
        Ok(())
    }

    pub fn upsert_host_project(
        &self,
        entry: &HostProjectEntry,
    ) -> Result<HostSyncState, StoreError> {
        {
            let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let (mut deleted, _) = Self::load_deleted_host_projects_conn(&tx)?;
            let rejected_by_tombstone = if let Some(&del_ts) = deleted.get(&entry.project_id) {
                // Reject stale pre-deletion project seeds/upserts so reconnecting offline devices
                // or secondary local databases never resurrect a deleted project on the daemon.
                if entry.updated_at_ms > 0 && del_ts >= entry.updated_at_ms {
                    true
                } else {
                    deleted.remove(&entry.project_id);
                    let clear_ts = entry.updated_at_ms.max(Utc::now().timestamp_millis());
                    Self::save_deleted_host_projects_conn(&tx, &mut deleted, clear_ts)?;
                    false
                }
            } else {
                false
            };
            if !rejected_by_tombstone {
                let dirs_json = serde_json::to_string(&entry.directories)?;
                tx.execute(
                    "INSERT INTO host_projects (
                        project_id, name, directories_json, sort_order, hidden, updated_at_ms
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                     ON CONFLICT(project_id) DO UPDATE SET
                        name = excluded.name,
                        directories_json = excluded.directories_json,
                        sort_order = excluded.sort_order,
                        hidden = excluded.hidden,
                        updated_at_ms = MAX(host_projects.updated_at_ms, excluded.updated_at_ms)
                     WHERE excluded.updated_at_ms >= host_projects.updated_at_ms
                        OR excluded.updated_at_ms = 0",
                    params![
                        entry.project_id,
                        entry.name,
                        dirs_json,
                        entry.sort_order,
                        i32::from(entry.hidden),
                        entry.updated_at_ms,
                    ],
                )?;
                tx.commit()?;
            }
        }
        self.get_host_sync_state()
    }

    pub fn delete_host_project(&self, project_id: &str) -> Result<HostSyncState, StoreError> {
        {
            let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let existing_proj_ts: Option<i64> = tx
                .query_row(
                    "SELECT updated_at_ms FROM host_projects WHERE project_id = ?1",
                    params![project_id],
                    |r| r.get(0),
                )
                .optional()?;
            let (mut deleted, deleted_kv_ts) = Self::load_deleted_host_projects_conn(&tx)?;
            let prev_del_ts = deleted.get(project_id).copied().unwrap_or(0);
            let del_ts = Utc::now()
                .timestamp_millis()
                .max(existing_proj_ts.unwrap_or(0).saturating_add(1))
                .max(prev_del_ts.saturating_add(1))
                .max(deleted_kv_ts);
            tx.execute(
                "DELETE FROM host_projects WHERE project_id = ?1",
                params![project_id],
            )?;
            if !project_id.trim().is_empty() {
                deleted.insert(project_id.to_string(), del_ts);
                Self::save_deleted_host_projects_conn(&tx, &mut deleted, del_ts)?;
            }
            if let Some(raw_order) = tx
                .query_row(
                    "SELECT value_json FROM host_kv WHERE key = 'project_order'",
                    [],
                    |r| r.get::<_, String>(0),
                )
                .optional()?
                && let Ok(mut order) = serde_json::from_str::<Vec<String>>(&raw_order)
            {
                let before = order.len();
                order.retain(|k| k != project_id);
                if order.len() != before {
                    let next_json = serde_json::to_string(&order)?;
                    tx.execute(
                        "INSERT INTO host_kv (key, value_json, updated_at_ms)
                         VALUES ('project_order', ?1, ?2)
                         ON CONFLICT(key) DO UPDATE SET
                            value_json = excluded.value_json,
                            updated_at_ms = MAX(host_kv.updated_at_ms, excluded.updated_at_ms)",
                        params![next_json, del_ts],
                    )?;
                }
            }
            tx.commit()?;
        }
        self.get_host_sync_state()
    }

    pub fn set_host_project_order(
        &self,
        project_order: &[String],
        project_sort_mode: Option<&str>,
    ) -> Result<HostSyncState, StoreError> {
        {
            let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let now_ms = Utc::now().timestamp_millis();
            let order_json = serde_json::to_string(project_order)?;
            tx.execute(
                "INSERT INTO host_kv (key, value_json, updated_at_ms)
                 VALUES ('project_order', ?1, ?2)
                 ON CONFLICT(key) DO UPDATE SET
                    value_json = excluded.value_json,
                    updated_at_ms = excluded.updated_at_ms",
                params![order_json, now_ms],
            )?;
            if let Some(mode) = project_sort_mode.map(str::trim).filter(|s| !s.is_empty()) {
                let mode_json = serde_json::to_string(mode)?;
                tx.execute(
                    "INSERT INTO host_kv (key, value_json, updated_at_ms)
                     VALUES ('project_sort_mode', ?1, ?2)
                     ON CONFLICT(key) DO UPDATE SET
                        value_json = excluded.value_json,
                        updated_at_ms = excluded.updated_at_ms
                     WHERE excluded.updated_at_ms >= host_kv.updated_at_ms",
                    params![mode_json, now_ms],
                )?;
                if let Some(parsed_sort) = orbit_protocol::SidebarSortMode::from_lossy_str(mode) {
                    let existing_raw: Option<String> = tx
                        .query_row(
                            "SELECT value_json FROM host_kv WHERE key = ?1",
                            params![KV_CLIENT_UI_PREFS_V2],
                            |r| r.get(0),
                        )
                        .optional()?;
                    let mut ui_state: ClientUiPrefsState = existing_raw
                        .as_deref()
                        .and_then(|raw| serde_json::from_str(raw).ok())
                        .unwrap_or_default();
                    let incoming_sort = ClientUiPrefsState {
                        sidebar_sort_mode: Some(orbit_protocol::TimedPref::new(
                            parsed_sort,
                            now_ms,
                        )),
                        ..Default::default()
                    };
                    if ui_state.merge_from(&incoming_sort).any_changed {
                        let raw_ui = serde_json::to_string(&ui_state)?;
                        let max_ts = ui_state.max_updated_at_ms().max(now_ms);
                        tx.execute(
                            "INSERT INTO host_kv (key, value_json, updated_at_ms)
                             VALUES (?1, ?2, ?3)
                             ON CONFLICT(key) DO UPDATE SET
                                value_json = excluded.value_json,
                                updated_at_ms = MAX(host_kv.updated_at_ms, excluded.updated_at_ms)",
                            params![KV_CLIENT_UI_PREFS_V2, raw_ui, max_ts],
                        )?;
                    }
                }
            }
            for (idx, key) in project_order.iter().enumerate() {
                let _ = tx.execute(
                    "UPDATE host_projects SET sort_order = ?1 WHERE project_id = ?2",
                    params![idx as i64, key],
                );
            }
            tx.commit()?;
        }
        self.get_host_sync_state()
    }

    /// Reorder pinned agents on this host (`ordered_agent_ids` from top to bottom) by assigning
    /// strictly descending `pinned_order` values anchored at `updated_at_ms`.
    pub fn reorder_pinned_agents(
        &self,
        ordered_agent_ids: &[String],
        updated_at_ms: i64,
    ) -> Result<Vec<AgentSummary>, StoreError> {
        if ordered_agent_ids.is_empty() {
            return Ok(Vec::new());
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let base_ts = updated_at_ms
            .max(Utc::now().timestamp_millis())
            .saturating_add(ordered_agent_ids.len() as i64);
        let mut updated_agents = Vec::new();
        let mut seen = std::collections::HashSet::new();
        let mut rank = 0i64;
        for raw_id in ordered_agent_ids {
            let aid = raw_id.trim();
            if aid.is_empty() || !seen.insert(aid.to_string()) {
                continue;
            }
            let next_order = base_ts.saturating_sub(rank);
            rank += 1;
            let rows = tx.execute(
                "UPDATE agents SET pinned_order = ?1 WHERE agent_id = ?2 AND is_pinned = 1",
                params![next_order, aid],
            )?;
            if rows > 0
                && let Some(ag) = query_agent_with_queue(&tx, aid)?
            {
                updated_agents.push(ag);
            }
        }
        tx.commit()?;
        Ok(updated_agents)
    }

    /// Merge cross-device UI preferences into `host_kv["client_ui_prefs_v2"]` using field-level LWW.
    /// Returns the updated [`HostSyncState`] plus whether any preference field actually changed.
    pub fn merge_host_client_ui_prefs(
        &self,
        incoming: &ClientUiPrefsState,
    ) -> Result<(HostSyncState, bool), StoreError> {
        let changed = {
            let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let existing_raw: Option<String> = tx
                .query_row(
                    "SELECT value_json FROM host_kv WHERE key = ?1",
                    params![KV_CLIENT_UI_PREFS_V2],
                    |r| r.get(0),
                )
                .optional()?;
            let mut state: ClientUiPrefsState = existing_raw
                .as_deref()
                .and_then(|raw| serde_json::from_str(raw).ok())
                .unwrap_or_default();
            let mask = state.merge_from(incoming);
            if mask.any_changed {
                let raw_json = serde_json::to_string(&state)?;
                let max_ts = state.max_updated_at_ms().max(Utc::now().timestamp_millis());
                tx.execute(
                    "INSERT INTO host_kv (key, value_json, updated_at_ms)
                     VALUES (?1, ?2, ?3)
                     ON CONFLICT(key) DO UPDATE SET
                        value_json = excluded.value_json,
                        updated_at_ms = MAX(host_kv.updated_at_ms, excluded.updated_at_ms)",
                    params![KV_CLIENT_UI_PREFS_V2, raw_json, max_ts],
                )?;
                if let Some(ref sort_mode) = state.sidebar_sort_mode {
                    let mode_json = serde_json::to_string(sort_mode.value.as_str())?;
                    tx.execute(
                        "INSERT INTO host_kv (key, value_json, updated_at_ms)
                         VALUES ('project_sort_mode', ?1, ?2)
                         ON CONFLICT(key) DO UPDATE SET
                            value_json = excluded.value_json,
                            updated_at_ms = excluded.updated_at_ms
                         WHERE excluded.updated_at_ms >= host_kv.updated_at_ms",
                        params![mode_json, sort_mode.updated_at_ms],
                    )?;
                }
                tx.commit()?;
            }
            mask.any_changed
        };
        Ok((self.get_host_sync_state()?, changed))
    }

    pub fn get_host_sync_state(&self) -> Result<HostSyncState, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT project_id, name, directories_json, sort_order, hidden, updated_at_ms
             FROM host_projects
             ORDER BY sort_order ASC, updated_at_ms DESC",
        )?;
        let mut max_updated: i64 = 0;
        let projects: Vec<HostProjectEntry> = stmt
            .query_map([], |row| {
                let dirs_str: String = row.get(2)?;
                let updated_at_ms: i64 = row.get(5)?;
                Ok(HostProjectEntry {
                    project_id: row.get(0)?,
                    name: row.get(1)?,
                    directories: serde_json::from_str(&dirs_str).unwrap_or_default(),
                    sort_order: row.get(3)?,
                    hidden: row.get::<_, i32>(4)? != 0,
                    updated_at_ms,
                })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        for p in &projects {
            max_updated = max_updated.max(p.updated_at_ms);
        }

        let order_row: Option<(String, i64)> = conn
            .query_row(
                "SELECT value_json, updated_at_ms FROM host_kv WHERE key = 'project_order'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let project_order: Vec<String> = match order_row {
            Some((raw, ts)) => {
                max_updated = max_updated.max(ts);
                serde_json::from_str(&raw).unwrap_or_default()
            }
            None => Vec::new(),
        };

        let mode_row: Option<(String, i64)> = conn
            .query_row(
                "SELECT value_json, updated_at_ms FROM host_kv WHERE key = 'project_sort_mode'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let project_sort_mode: Option<String> = match mode_row {
            Some((raw, ts)) => {
                max_updated = max_updated.max(ts);
                serde_json::from_str(&raw).ok()
            }
            None => None,
        };

        let ui_prefs_row: Option<(String, i64)> = conn
            .query_row(
                "SELECT value_json, updated_at_ms FROM host_kv WHERE key = ?1",
                params![KV_CLIENT_UI_PREFS_V2],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let client_ui_prefs: Option<ClientUiPrefsState> = match ui_prefs_row {
            Some((raw, ts)) => {
                max_updated = max_updated.max(ts);
                serde_json::from_str::<ClientUiPrefsState>(&raw)
                    .ok()
                    .filter(|s| !s.is_empty())
            }
            None => None,
        };

        let (deleted_projects, deleted_kv_ts) = Self::load_deleted_host_projects_conn(&conn)?;
        max_updated = max_updated.max(deleted_kv_ts);
        for &del_ts in deleted_projects.values() {
            max_updated = max_updated.max(del_ts);
        }

        Ok(HostSyncState {
            projects,
            deleted_projects,
            project_order,
            project_sort_mode,
            client_ui_prefs,
            updated_at_ms: max_updated,
        })
    }

    // --- Client Local KV (global cross-host project order & sort prefs) ---

    pub fn get_client_kv(&self, key: &str) -> Result<Option<String>, StoreError> {
        let conn = self.read_conn()?;
        let raw: Option<String> = conn
            .query_row(
                "SELECT value_json FROM client_kv WHERE key = ?1",
                [key],
                |r| r.get(0),
            )
            .optional()?;
        if key == crate::secrets::CLOUD_CONFIG {
            return raw
                .map(|raw| {
                    self.secrets
                        .cloud_fields(&raw, crate::secrets::SecretEnvelope::open)
                })
                .transpose();
        }
        Ok(raw)
    }

    pub fn set_client_kv(
        &self,
        key: &str,
        value_json: &str,
        updated_at_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let sealed;
        let value_json = if key == crate::secrets::CLOUD_CONFIG && self.secrets.0.is_some() {
            sealed = self
                .secrets
                .cloud_fields(value_json, crate::secrets::SecretEnvelope::seal)?;
            &sealed
        } else {
            value_json
        };
        conn.execute(
            "INSERT INTO client_kv (key, value_json, updated_at_ms)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = excluded.updated_at_ms",
            params![key, value_json, updated_at_ms],
        )?;
        Ok(())
    }

    pub fn delete_client_kv(&self, key: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute("DELETE FROM client_kv WHERE key = ?1", params![key])?;
        Ok(())
    }

    pub fn get_composer_draft(&self, draft_key: &str) -> Result<Option<String>, StoreError> {
        let conn = self.read_conn()?;
        let raw: Option<String> = conn
            .query_row(
                "SELECT draft_json FROM composer_drafts WHERE draft_key = ?1",
                params![draft_key],
                |r| r.get(0),
            )
            .optional()?;
        Ok(raw)
    }

    pub fn set_composer_draft(
        &self,
        draft_key: &str,
        draft_json: &str,
        updated_at_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO composer_drafts (draft_key, draft_json, updated_at_ms)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(draft_key) DO UPDATE SET
                draft_json = excluded.draft_json,
                updated_at_ms = excluded.updated_at_ms",
            params![draft_key, draft_json, updated_at_ms],
        )?;
        Ok(())
    }

    pub fn delete_composer_draft(&self, draft_key: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM composer_drafts WHERE draft_key = ?1",
            params![draft_key],
        )?;
        Ok(())
    }

    // --- Mission Workspace Shared Blackboard & Activity Events ---

    pub fn get_workspace_board(
        &self,
        workspace_id: &str,
    ) -> Result<Option<WorkspaceBoardSnapshot>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT workspace_id, content, revision, updated_by, board_path, updated_at
             FROM workspace_boards WHERE workspace_id = ?1",
            params![workspace_id],
            |row| {
                let ts: String = row.get(5)?;
                Ok(WorkspaceBoardSnapshot {
                    workspace_id: row.get(0)?,
                    content: row.get(1)?,
                    revision: row.get::<_, i64>(2)?.max(0) as u64,
                    updated_by: row.get(3)?,
                    board_path: row.get(4)?,
                    updated_at: parse_ts(&ts),
                })
            },
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn upsert_workspace_board(
        &self,
        workspace_id: &str,
        content: &str,
        updated_by: Option<&str>,
        board_path: Option<&str>,
    ) -> Result<WorkspaceBoardSnapshot, StoreError> {
        let owned = content.to_string();
        match self.upsert_workspace_board_with_cas(
            workspace_id,
            None,
            updated_by,
            board_path,
            move |_| owned,
        )? {
            Ok(snap) | Err(snap) => Ok(snap),
        }
    }

    /// Atomically inspect and update `workspace_boards` within a single SQLite transaction,
    /// optionally enforcing optimistic concurrency (`expected_revision`).
    ///
    /// Returns `Ok(Ok(snapshot))` on commit, or `Ok(Err(current_snapshot))` when
    /// `expected_revision` mismatches the current database revision (leaving the row untouched).
    pub fn upsert_workspace_board_with_cas<F>(
        &self,
        workspace_id: &str,
        expected_revision: Option<u64>,
        updated_by: Option<&str>,
        board_path: Option<&str>,
        build_content: F,
    ) -> Result<Result<WorkspaceBoardSnapshot, WorkspaceBoardSnapshot>, StoreError>
    where
        F: FnOnce(Option<&str>) -> String,
    {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        type ExistingBoardRow = (String, i64, Option<String>, Option<String>, String);
        let existing_row: Option<ExistingBoardRow> = tx
            .query_row(
                "SELECT content, revision, updated_by, board_path, updated_at
                 FROM workspace_boards WHERE workspace_id = ?1",
                params![workspace_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .optional()?;

        let prev_rev = existing_row
            .as_ref()
            .map(|r| r.1.max(0) as u64)
            .unwrap_or(0);
        if let Some(exp) = expected_revision
            && prev_rev != exp
        {
            let current_snapshot = match existing_row {
                Some((cur_content, cur_rev, cur_by, cur_path, cur_ts)) => WorkspaceBoardSnapshot {
                    workspace_id: workspace_id.to_string(),
                    content: cur_content,
                    revision: cur_rev.max(0) as u64,
                    updated_by: cur_by,
                    updated_at: parse_ts(&cur_ts),
                    board_path: cur_path,
                },
                None => WorkspaceBoardSnapshot {
                    workspace_id: workspace_id.to_string(),
                    content: String::new(),
                    revision: 0,
                    updated_by: None,
                    updated_at: Utc::now(),
                    board_path: board_path.map(ToOwned::to_owned),
                },
            };
            return Ok(Err(current_snapshot));
        }

        let existing_content = existing_row.as_ref().map(|r| r.0.as_str());
        let final_content = build_content(existing_content);
        let next_rev = (prev_rev as i64).saturating_add(1);
        let now = Utc::now();
        let now_str = now.to_rfc3339();
        tx.execute(
            "INSERT INTO workspace_boards (
                workspace_id, content, revision, updated_by, board_path, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(workspace_id) DO UPDATE SET
                content = excluded.content,
                revision = excluded.revision,
                updated_by = excluded.updated_by,
                board_path = COALESCE(excluded.board_path, workspace_boards.board_path),
                updated_at = excluded.updated_at",
            params![
                workspace_id,
                final_content,
                next_rev,
                updated_by,
                board_path,
                now_str
            ],
        )?;
        if let Some(extracted_goal) = extract_goal_section_from_board(&final_content) {
            tx.execute(
                "UPDATE workspaces SET board_revision = ?1, mission_goal = ?2, is_curated = 1, updated_at = ?3 WHERE workspace_id = ?4",
                params![next_rev, extracted_goal, now_str, workspace_id],
            )?;
        } else {
            tx.execute(
                "UPDATE workspaces SET board_revision = ?1, updated_at = ?2 WHERE workspace_id = ?3",
                params![next_rev, now_str, workspace_id],
            )?;
        }
        let final_path: Option<String> = tx
            .query_row(
                "SELECT board_path FROM workspace_boards WHERE workspace_id = ?1",
                params![workspace_id],
                |r| r.get(0),
            )
            .optional()?
            .flatten();
        tx.commit()?;
        Ok(Ok(WorkspaceBoardSnapshot {
            workspace_id: workspace_id.to_string(),
            content: final_content,
            revision: next_rev as u64,
            updated_by: updated_by.map(ToOwned::to_owned),
            updated_at: now,
            board_path: final_path,
        }))
    }

    /// Atomically reset a workspace's Shared Blackboard (`BOARD.md`) for a new objective while
    /// preserving sidebar Conversations, returning any substantive previous board content for
    /// on-disk `BOARD.history.md` archiving and advancing `board_reset_seq` so prior file edits
    /// no longer trigger stale conflict warnings or stale auto-clustering matches.
    pub fn reset_workspace_board(
        &self,
        workspace_id: &str,
        new_goal: Option<&str>,
        keep_notes: Option<&str>,
        updated_by: Option<&str>,
        board_path: Option<&str>,
    ) -> Result<ResetWorkspaceBoardOutcome, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        let ws_title: String = tx
            .query_row(
                "SELECT title FROM workspaces WHERE workspace_id = ?1",
                params![workspace_id],
                |r| r.get(0),
            )
            .optional()?
            .ok_or_else(|| {
                StoreError::InvalidArgument(format!("workspace `{workspace_id}` not found"))
            })?;

        let existing_row: Option<(String, i64, Option<String>)> = tx
            .query_row(
                "SELECT content, revision, board_path FROM workspace_boards WHERE workspace_id = ?1",
                params![workspace_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;

        let prev_rev = existing_row
            .as_ref()
            .map(|r| r.1.max(0) as u64)
            .unwrap_or(0);
        let previous_content = existing_row
            .as_ref()
            .map(|r| r.0.clone())
            .filter(|c| board_has_substantive_content(c));

        let clean_goal = new_goal.map(str::trim).filter(|s| !s.is_empty());
        let fresh_content = build_clean_board_markdown(&ws_title, clean_goal, keep_notes);
        let next_rev = (prev_rev as i64).saturating_add(1);
        let now = Utc::now();
        let now_str = now.to_rfc3339();

        let max_event_seq: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM workspace_events WHERE workspace_id = ?1",
                params![workspace_id],
                |r| r.get(0),
            )
            .unwrap_or(0);

        tx.execute(
            "INSERT INTO workspace_boards (
                workspace_id, content, revision, updated_by, board_path, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(workspace_id) DO UPDATE SET
                content = excluded.content,
                revision = excluded.revision,
                updated_by = excluded.updated_by,
                board_path = COALESCE(excluded.board_path, workspace_boards.board_path),
                updated_at = excluded.updated_at",
            params![
                workspace_id,
                fresh_content,
                next_rev,
                updated_by,
                board_path,
                now_str
            ],
        )?;

        tx.execute(
            "UPDATE workspaces
             SET mission_goal = ?1,
                 board_revision = ?2,
                 board_reset_seq = ?3,
                 is_curated = 1,
                 updated_at = ?4
             WHERE workspace_id = ?5",
            params![clean_goal, next_rev, max_event_seq, now_str, workspace_id],
        )?;

        let final_path: Option<String> = tx
            .query_row(
                "SELECT board_path FROM workspace_boards WHERE workspace_id = ?1",
                params![workspace_id],
                |r| r.get(0),
            )
            .optional()?
            .flatten();

        let select_sql =
            format!("SELECT {WORKSPACE_SELECT_COLS} FROM workspaces WHERE workspace_id = ?1");
        let updated_ws = tx.query_row(&select_sql, params![workspace_id], map_workspace_row)?;

        tx.commit()?;

        Ok(ResetWorkspaceBoardOutcome {
            previous_content,
            previous_revision: prev_rev,
            board: WorkspaceBoardSnapshot {
                workspace_id: workspace_id.to_string(),
                content: fresh_content,
                revision: next_rev as u64,
                updated_by: updated_by.map(ToOwned::to_owned),
                updated_at: now,
                board_path: final_path,
            },
            workspace: updated_ws,
        })
    }

    pub fn append_workspace_event(
        &self,
        workspace_id: &str,
        agent_id: Option<&str>,
        agent_handle: Option<&str>,
        kind: WorkspaceEventKind,
        summary: &str,
        file_path: Option<&str>,
    ) -> Result<WorkspaceEventRecord, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now = Utc::now();
        let kind_str = workspace_event_kind_str(kind);
        tx.execute(
            "INSERT INTO workspace_events (
                workspace_id, agent_id, agent_handle, kind, summary, file_path, created_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                workspace_id,
                agent_id,
                agent_handle,
                kind_str,
                summary,
                file_path,
                now.to_rfc3339(),
            ],
        )?;
        let seq = tx.last_insert_rowid() as u64;
        // Keep bounded history per workspace (latest 200 events)
        tx.execute(
            "DELETE FROM workspace_events
             WHERE workspace_id = ?1
               AND seq NOT IN (
                   SELECT seq FROM workspace_events
                   WHERE workspace_id = ?1
                   ORDER BY seq DESC
                   LIMIT 200
               )",
            params![workspace_id],
        )?;
        tx.commit()?;
        Ok(WorkspaceEventRecord {
            seq,
            workspace_id: workspace_id.to_string(),
            agent_id: agent_id.map(ToOwned::to_owned),
            agent_handle: agent_handle.map(ToOwned::to_owned),
            kind,
            summary: summary.to_string(),
            file_path: file_path.map(ToOwned::to_owned),
            created_at: now,
        })
    }

    pub fn list_workspace_events(
        &self,
        workspace_id: &str,
        limit: usize,
    ) -> Result<Vec<WorkspaceEventRecord>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT seq, workspace_id, agent_id, agent_handle, kind, summary, file_path, created_at
             FROM workspace_events
             WHERE workspace_id = ?1
             ORDER BY seq DESC
             LIMIT ?2",
        )?;
        let mut rows: Vec<WorkspaceEventRecord> = stmt
            .query_map(params![workspace_id, limit.clamp(1, 200) as i64], |row| {
                let kind_s: String = row.get(4)?;
                let ts_s: String = row.get(7)?;
                Ok(WorkspaceEventRecord {
                    seq: row.get::<_, i64>(0)? as u64,
                    workspace_id: row.get(1)?,
                    agent_id: row.get(2)?,
                    agent_handle: row.get(3)?,
                    kind: parse_workspace_event_kind(&kind_s),
                    summary: row.get(5)?,
                    file_path: row.get(6)?,
                    created_at: parse_ts(&ts_s),
                })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        rows.reverse();
        Ok(rows)
    }

    /// Return distinct peer `(agent_id, agent_handle)` pairs who edited `file_path` in `workspace_id`
    /// after `since`, after the latest `board_reset_seq`, AND after the latest matching
    /// `conflict_resolved` watermark (excluding `exclude_agent_id`). Used by the live Conflict Radar.
    pub fn recent_workspace_file_editors(
        &self,
        workspace_id: &str,
        file_path: &str,
        exclude_agent_id: &str,
        since: DateTime<Utc>,
    ) -> Result<Vec<(String, Option<String>)>, StoreError> {
        let conn = self.read_conn()?;
        let sql = if cfg!(windows) {
            "SELECT DISTINCT agent_id, agent_handle
             FROM workspace_events
             WHERE workspace_id = ?1
               AND seq > MAX(
                   COALESCE((SELECT board_reset_seq FROM workspaces WHERE workspace_id = ?1), 0),
                   COALESCE((
                       SELECT MAX(seq) FROM workspace_events
                       WHERE workspace_id = ?1
                         AND kind = 'conflict_resolved'
                         AND (file_path IS NULL OR file_path = '' OR LOWER(file_path) = LOWER(?2))
                   ), 0)
               )
               AND kind = 'file_edited'
               AND LOWER(file_path) = LOWER(?2)
               AND agent_id IS NOT NULL
               AND agent_id != ?3
               AND created_at >= ?4"
        } else {
            "SELECT DISTINCT agent_id, agent_handle
             FROM workspace_events
             WHERE workspace_id = ?1
               AND seq > MAX(
                   COALESCE((SELECT board_reset_seq FROM workspaces WHERE workspace_id = ?1), 0),
                   COALESCE((
                       SELECT MAX(seq) FROM workspace_events
                       WHERE workspace_id = ?1
                         AND kind = 'conflict_resolved'
                         AND (file_path IS NULL OR file_path = '' OR file_path = ?2)
                   ), 0)
               )
               AND kind = 'file_edited'
               AND file_path = ?2
               AND agent_id IS NOT NULL
               AND agent_id != ?3
               AND created_at >= ?4"
        };
        let mut stmt = conn.prepare(sql)?;
        let rows = stmt.query_map(
            params![
                workspace_id,
                file_path,
                exclude_agent_id,
                since.to_rfc3339()
            ],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?)),
        )?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    /// Return distinct recently edited file paths in `workspace_id` since the latest `board_reset_seq` (used by auto-clustering).
    pub fn list_workspace_edited_files(
        &self,
        workspace_id: &str,
        limit: usize,
    ) -> Result<Vec<String>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT DISTINCT file_path
             FROM workspace_events
             WHERE workspace_id = ?1
               AND seq > COALESCE((SELECT board_reset_seq FROM workspaces WHERE workspace_id = ?1), 0)
               AND kind = 'file_edited'
               AND file_path IS NOT NULL
             ORDER BY seq DESC
             LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![workspace_id, limit as i64], |r| {
            r.get::<_, String>(0)
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    /// Return workspace events occurring after `board_reset_seq` (used by live Conflict Radar & `<orbit-workspace>` injection).
    pub fn list_active_workspace_events(
        &self,
        workspace_id: &str,
        limit: usize,
    ) -> Result<Vec<WorkspaceEventRecord>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT seq, workspace_id, agent_id, agent_handle, kind, summary, file_path, created_at
             FROM workspace_events
             WHERE workspace_id = ?1
               AND seq > COALESCE((SELECT board_reset_seq FROM workspaces WHERE workspace_id = ?1), 0)
             ORDER BY seq DESC
             LIMIT ?2",
        )?;
        let mut rows: Vec<WorkspaceEventRecord> = stmt
            .query_map(params![workspace_id, limit.clamp(1, 200) as i64], |row| {
                let kind_s: String = row.get(4)?;
                let ts_s: String = row.get(7)?;
                Ok(WorkspaceEventRecord {
                    seq: row.get::<_, i64>(0)? as u64,
                    workspace_id: row.get(1)?,
                    agent_id: row.get(2)?,
                    agent_handle: row.get(3)?,
                    kind: parse_workspace_event_kind(&kind_s),
                    summary: row.get(5)?,
                    file_path: row.get(6)?,
                    created_at: parse_ts(&ts_s),
                })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        rows.reverse();
        Ok(rows)
    }
}

pub(crate) fn attention_state_from_str(raw: &str) -> AttentionState {
    match raw {
        "finished" => AttentionState::Finished,
        "error" => AttentionState::Error,
        "permission" => AttentionState::Permission,
        "manual_unread" => AttentionState::ManualUnread,
        _ => AttentionState::None,
    }
}

fn workspace_event_kind_str(kind: WorkspaceEventKind) -> &'static str {
    match kind {
        WorkspaceEventKind::PeerJoined => "peer_joined",
        WorkspaceEventKind::PeerFinished => "peer_finished",
        WorkspaceEventKind::BoardUpdated => "board_updated",
        WorkspaceEventKind::PeerMessage => "peer_message",
        WorkspaceEventKind::FileEdited => "file_edited",
        WorkspaceEventKind::ConflictWarning => "conflict_warning",
        WorkspaceEventKind::ConflictResolved => "conflict_resolved",
        WorkspaceEventKind::WorkspaceMerged => "workspace_merged",
    }
}

fn parse_workspace_event_kind(raw: &str) -> WorkspaceEventKind {
    match raw {
        "peer_joined" => WorkspaceEventKind::PeerJoined,
        "peer_finished" => WorkspaceEventKind::PeerFinished,
        "board_updated" => WorkspaceEventKind::BoardUpdated,
        "peer_message" => WorkspaceEventKind::PeerMessage,
        "file_edited" => WorkspaceEventKind::FileEdited,
        "conflict_warning" => WorkspaceEventKind::ConflictWarning,
        "conflict_resolved" => WorkspaceEventKind::ConflictResolved,
        "workspace_merged" => WorkspaceEventKind::WorkspaceMerged,
        _ => WorkspaceEventKind::PeerMessage,
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use chrono::{Duration, Utc};
    use orbit_protocol::{
        AgentStatus, AgentSummary, AttentionState, HostProjectEntry, ProviderKind, SessionMode,
        WorkspaceClusterSuggestion, WorkspaceEventKind, WorkspaceSetupStatus, WorkspaceSummary,
    };

    use crate::OrbitStore;
    use crate::workspace_sync::{LABEL_HANDLE_ALIASES, MAX_HANDLE_ALIASES};

    fn sample_ws(id: &str, title: &str, cwd: &str) -> WorkspaceSummary {
        WorkspaceSummary {
            workspace_id: id.into(),
            title: title.into(),
            cwd: cwd.into(),
            git_branch: Some("main".into()),
            is_worktree: false,
            updated_at: Utc::now(),
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: Some("Sync across devices".into()),
            project_root: Some(cwd.into()),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: true,
        }
    }

    fn sample_agent(id: &str, ws_id: &str, cwd: &str, latest_seq: u64) -> AgentSummary {
        let now = Utc::now();
        AgentSummary {
            agent_id: id.into(),
            workspace_id: ws_id.into(),
            cwd: cwd.into(),
            title: format!("Agent {id}"),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::Finished,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: Some("lead".into()),
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        }
    }

    #[test]
    fn read_seq_monotonic_manual_unread_and_pin_sync() {
        let store = OrbitStore::open_in_memory().expect("open");
        store
            .upsert_workspace(&sample_ws("ws_1", "Sync", "/repo"))
            .expect("ws");
        store
            .upsert_agent(&sample_agent("ag_1", "ws_1", "/repo", 42), None)
            .expect("ag");

        // Mark read to 42 clears Finished attention and advances read_seq
        let after_read = store
            .mark_agent_read_seq("ag_1", Some(42))
            .expect("read")
            .expect("agent");
        assert_eq!(after_read.read_seq, 42);
        assert_eq!(after_read.attention, AttentionState::None);

        // Stale lower read_seq must NEVER regress read_seq and must report changed=false
        let (after_stale, stale_changed) = store
            .mark_agent_read_seq_with_changed("ag_1", Some(10))
            .expect("stale")
            .expect("agent");
        assert_eq!(after_stale.read_seq, 42);
        assert!(!stale_changed);

        // Idempotent same read_seq with AttentionState::None must also report changed=false
        let (after_same, same_changed) = store
            .mark_agent_read_seq_with_changed("ag_1", Some(42))
            .expect("same")
            .expect("agent");
        assert_eq!(after_same.read_seq, 42);
        assert!(!same_changed);

        // Manual unread preserves read_seq=42 and sets AttentionState::ManualUnread
        let after_unread = store
            .mark_agent_unread("ag_1")
            .expect("unread")
            .expect("agent");
        assert_eq!(after_unread.read_seq, 42);
        assert_eq!(after_unread.attention, AttentionState::ManualUnread);

        // Reading again clears ManualUnread
        let cleared = store
            .mark_agent_read_seq("ag_1", Some(42))
            .expect("clear")
            .expect("agent");
        assert_eq!(cleared.attention, AttentionState::None);

        // Pin sync
        let pinned = store
            .set_agent_pinned("ag_1", true, Some(999))
            .expect("pin")
            .expect("agent");
        assert!(pinned.is_pinned);
        assert_eq!(pinned.pinned_order, 999);
    }

    #[test]
    fn host_projects_order_workspace_board_events_and_merge() {
        let store = OrbitStore::open_in_memory().expect("open");
        store
            .upsert_host_project(&HostProjectEntry {
                project_id: "p_a".into(),
                name: "Alpha".into(),
                directories: vec!["/alpha".into()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: 100,
            })
            .expect("p_a");
        store
            .upsert_host_project(&HostProjectEntry {
                project_id: "p_b".into(),
                name: "Beta".into(),
                directories: vec!["/beta".into()],
                sort_order: 1,
                hidden: false,
                updated_at_ms: 200,
            })
            .expect("p_b");
        let sync = store
            .set_host_project_order(&["p_b".into(), "p_a".into()], Some("manual"))
            .expect("order");
        assert_eq!(sync.project_order, vec!["p_b", "p_a"]);
        assert_eq!(sync.project_sort_mode.as_deref(), Some("manual"));
        assert_eq!(sync.projects[0].project_id, "p_b");

        // Workspace board + events + conflict editors + merge
        store
            .upsert_workspace(&sample_ws("ws_src", "Source", "/repo"))
            .expect("ws_src");
        store
            .upsert_workspace(&sample_ws("ws_dst", "Target", "/repo"))
            .expect("ws_dst");
        store
            .upsert_agent(&sample_agent("ag_a", "ws_src", "/repo", 5), None)
            .expect("ag_a");
        store
            .upsert_agent(&sample_agent("ag_b", "ws_dst", "/repo", 8), None)
            .expect("ag_b");

        let b1 = store
            .upsert_workspace_board(
                "ws_dst",
                "## Goal\nShip v0.6",
                Some("lead"),
                Some("/tmp/BOARD.md"),
            )
            .expect("board1");
        assert_eq!(b1.revision, 1);
        let b2 = store
            .upsert_workspace_board(
                "ws_dst",
                "## Goal\nShip v0.6\n## Done",
                Some("reviewer"),
                None,
            )
            .expect("board2");
        assert_eq!(b2.revision, 2);
        assert_eq!(b2.board_path.as_deref(), Some("/tmp/BOARD.md"));

        store
            .append_workspace_event(
                "ws_dst",
                Some("ag_b"),
                Some("backend"),
                WorkspaceEventKind::FileEdited,
                "Edited src/lib.rs",
                Some("src/lib.rs"),
            )
            .expect("ev1");
        let editors = store
            .recent_workspace_file_editors(
                "ws_dst",
                "src/lib.rs",
                "ag_a",
                Utc::now() - Duration::minutes(5),
            )
            .expect("editors");
        assert_eq!(editors.len(), 1);
        assert_eq!(editors[0].0, "ag_b");

        store
            .set_agent_cluster_suggestion(
                "ag_a",
                Some(&WorkspaceClusterSuggestion {
                    target_workspace_id: "ws_dst".into(),
                    target_workspace_title: "Target".into(),
                    confidence: 0.88,
                    reason: "Shared files".into(),
                    auto_applied: false,
                    previous_workspace_id: None,
                }),
            )
            .expect("suggest");
        let moved = store.merge_workspaces("ws_src", "ws_dst").expect("merge");
        assert_eq!(moved, 1);
        let ag_a = store.get_agent("ag_a").expect("get").expect("some");
        assert_eq!(ag_a.workspace_id, "ws_dst");
        assert!(ag_a.cluster_suggestion.is_none());
        let src_ws = store.get_workspace("ws_src").expect("get").expect("some");
        assert!(src_ws.archived_at.is_some());
    }

    #[test]
    fn workspace_board_cas_enforces_expected_revision() {
        let store = OrbitStore::open_in_memory().expect("open");
        store
            .upsert_workspace(&sample_ws("ws_cas", "CAS", "/repo"))
            .expect("ws");

        let ok1 = store
            .upsert_workspace_board_with_cas("ws_cas", Some(0), Some("proto"), None, |_| {
                "# CAS\n\n## Decisions\nv1\n".into()
            })
            .expect("cas1")
            .expect("rev 0 matches");
        assert_eq!(ok1.revision, 1);

        let conflict = store
            .upsert_workspace_board_with_cas("ws_cas", Some(0), Some("core"), None, |_| {
                "stale".into()
            })
            .expect("cas2");
        let cur = conflict.expect_err("stale rev 0 must conflict");
        assert_eq!(cur.revision, 1);
        assert!(cur.content.contains("v1"));

        let ok2 = store
            .upsert_workspace_board_with_cas("ws_cas", Some(1), Some("core"), None, |prev| {
                format!("{}\n## Tasks\ncore done\n", prev.unwrap_or(""))
            })
            .expect("cas3")
            .expect("rev 1 matches");
        assert_eq!(ok2.revision, 2);
        assert!(ok2.content.contains("v1"));
        assert!(ok2.content.contains("core done"));
    }

    #[test]
    fn handle_rename_preserves_bounded_aliases() {
        let store = OrbitStore::open_in_memory().expect("open");
        store
            .upsert_workspace(&sample_ws("ws_alias", "Alias Test", "/repo"))
            .expect("ws");
        let mut ag = sample_agent("ag_alias", "ws_alias", "/repo", 1);
        ag.handle = Some("我这边对orbit".into());
        store.upsert_agent(&ag, None).expect("upsert");

        // Rename via semantic identity: old handle must move into `orbit.handle_aliases`
        let r1 = store
            .set_agent_semantic_identity("ag_alias", Some("大会话性能优化"), None, None)
            .expect("rename 1")
            .expect("exists");
        assert_eq!(r1.handle.as_deref(), Some("大会话性能优化"));
        assert_eq!(
            r1.labels.get(LABEL_HANDLE_ALIASES).map(String::as_str),
            Some("我这边对orbit")
        );

        // Chain renames: verify prepending, case-insensitive deduplication, active handle exclusion, and cap at 8
        let mut current = r1;
        for idx in 0..10 {
            let next = format!("alias-{idx}");
            current = store
                .set_agent_handle(&current.agent_id, Some(&next))
                .expect("rename")
                .expect("exists");
        }
        let aliases: Vec<&str> = current
            .labels
            .get(LABEL_HANDLE_ALIASES)
            .map(String::as_str)
            .unwrap_or("")
            .split(',')
            .collect();
        assert_eq!(aliases.len(), MAX_HANDLE_ALIASES);
        assert_eq!(aliases[0], "alias-8");
        assert!(!aliases.contains(&"alias-9"));

        // Renaming back to an older alias removes the active name from the alias list
        let back = store
            .set_agent_handle(&current.agent_id, Some("ALIAS-8"))
            .expect("rename back")
            .expect("exists");
        assert_eq!(back.handle.as_deref(), Some("ALIAS-8"));
        let back_aliases: Vec<&str> = back
            .labels
            .get(LABEL_HANDLE_ALIASES)
            .map(String::as_str)
            .unwrap_or("")
            .split(',')
            .collect();
        assert_eq!(back_aliases[0], "alias-9");
        assert!(
            !back_aliases
                .iter()
                .any(|a| a.eq_ignore_ascii_case("alias-8"))
        );
    }

    #[test]
    fn update_agent_fields_records_previous_handle_aliases_with_and_without_labels() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_upd_alias".into(),
                title: "Alias Update".into(),
                cwd: "/repo".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("ws");

        let mut initial_labels = std::collections::HashMap::new();
        initial_labels.insert("role".into(), "worker".into());
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: "ag_upd_alias".into(),
                    workspace_id: "ws_upd_alias".into(),
                    cwd: "/repo".into(),
                    title: "Worker Session".into(),
                    provider: orbit_protocol::ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: orbit_protocol::SessionMode::AcceptEdits,
                    status: orbit_protocol::AgentStatus::Idle,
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
                    labels: initial_labels,
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: Some("beta".into()),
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
            .expect("agent");

        // Rename via update_agent_fields with `labels = None` -> must still record `"beta"`
        store
            .update_agent_fields(
                "ag_upd_alias",
                None,
                None,
                None,
                None,
                None,
                Some("beta-renamed"),
                None,
                None,
            )
            .expect("rename without labels");
        let after_first = store
            .get_agent("ag_upd_alias")
            .expect("get")
            .expect("exists");
        assert_eq!(after_first.handle.as_deref(), Some("beta-renamed"));
        assert_eq!(
            after_first
                .labels
                .get(LABEL_HANDLE_ALIASES)
                .map(String::as_str),
            Some("beta")
        );
        assert_eq!(
            after_first.labels.get("role").map(String::as_str),
            Some("worker")
        );

        // Rename again WITH `labels = Some(...)` and `title = Some(...)` -> single SQL update must keep both
        let mut extra_labels = std::collections::HashMap::new();
        extra_labels.insert("orbit.title_locked".into(), "1".into());
        store
            .update_agent_fields(
                "ag_upd_alias",
                Some("Renamed Title"),
                None,
                None,
                None,
                Some(&extra_labels),
                Some("beta-v3"),
                None,
                None,
            )
            .expect("rename with labels");
        let after_second = store
            .get_agent("ag_upd_alias")
            .expect("get 2")
            .expect("exists 2");
        assert_eq!(after_second.title, "Renamed Title");
        assert_eq!(after_second.handle.as_deref(), Some("beta-v3"));
        assert_eq!(
            after_second
                .labels
                .get("orbit.title_locked")
                .map(String::as_str),
            Some("1")
        );
        assert_eq!(
            after_second
                .labels
                .get(LABEL_HANDLE_ALIASES)
                .map(String::as_str),
            Some("beta-renamed,beta")
        );
    }

    #[test]
    fn goal_and_board_stay_bidirectionally_synced_and_reset_advances_conflict_watermark() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_reuse".into(),
                title: "Auth Arena".into(),
                cwd: "/repo".into(),
                git_branch: Some("main".into()),
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: Some("Initial JWT migration".into()),
                project_root: Some("/repo".into()),
                board_revision: 0,
                title_locked: true,
                auto_clustered: false,
                is_curated: true,
            })
            .expect("ws");

        // 1. Editing `## Goal` via board CAS automatically updates `workspaces.mission_goal`
        let board_v1 = store
            .upsert_workspace_board(
                "ws_reuse",
                "# Auth Arena\n\n## Goal\nImplement OAuth2 PKCE\n\n## Tasks\n- Old task A\n",
                Some("lead"),
                Some("/tmp/BOARD.md"),
            )
            .expect("board v1");
        assert_eq!(board_v1.revision, 1);
        let ws_after_board = store
            .get_workspace("ws_reuse")
            .expect("get ws")
            .expect("exists");
        assert_eq!(
            ws_after_board.mission_goal.as_deref(),
            Some("Implement OAuth2 PKCE")
        );

        // 2. Updating workspace goal via `update_workspace_goal_and_board` syncs `BOARD.md` `## Goal`
        let (ws_v2, synced_board) = store
            .update_workspace_goal_and_board(
                "ws_reuse",
                None,
                Some("Harden refresh token rotation"),
                None,
                None,
            )
            .expect("update goal");
        assert_eq!(
            ws_v2.expect("ws").mission_goal.as_deref(),
            Some("Harden refresh token rotation")
        );
        let synced = synced_board.expect("synced board");
        assert!(
            synced
                .content
                .contains("## Goal\nHarden refresh token rotation")
        );
        assert!(synced.content.contains("- Old task A"));

        // Record a file edit in phase 1
        store
            .append_workspace_event(
                "ws_reuse",
                Some("ag_old"),
                Some("lead"),
                WorkspaceEventKind::FileEdited,
                "Edited src/jwt.rs",
                Some("src/jwt.rs"),
            )
            .expect("append event");
        assert_eq!(
            store
                .list_workspace_edited_files("ws_reuse", 10)
                .expect("edited")
                .len(),
            1
        );

        // 3. Resetting board captures old content for `BOARD.history.md`, sets clean Goal + Standing Notes,
        //    and advances `board_reset_seq` so old file edits no longer pollute clustering/conflicts.
        let reset = store
            .reset_workspace_board(
                "ws_reuse",
                Some("Add WebAuthn passkeys"),
                Some("- Never store raw credential secrets in logs"),
                Some("router"),
                Some("/tmp/BOARD.md"),
            )
            .expect("reset board");
        assert!(
            reset
                .previous_content
                .as_deref()
                .is_some_and(|c| c.contains("- Old task A")),
            "previous substantive board content must be returned for history backup"
        );
        assert_eq!(
            reset.workspace.mission_goal.as_deref(),
            Some("Add WebAuthn passkeys")
        );
        assert!(
            reset
                .board
                .content
                .contains("## Goal\nAdd WebAuthn passkeys")
        );
        assert!(
            reset
                .board
                .content
                .contains("## Standing Notes\n- Never store raw credential secrets in logs")
        );
        assert!(!reset.board.content.contains("- Old task A"));
        assert!(
            store
                .list_workspace_edited_files("ws_reuse", 10)
                .expect("edited after reset")
                .is_empty(),
            "stale file edits before board reset must not pollute active workspace edited files"
        );
    }

    #[test]
    fn legacy_backfill_rescues_router_conversations_and_locks_subagents() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_mig".into(),
                title: "Mig".into(),
                cwd: "/repo".into(),
                git_branch: None,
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
            .expect("ws");

        let mk_ag = |id: &str,
                     parent: Option<&str>,
                     parent_host: Option<&str>,
                     labels: HashMap<String, String>| AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_mig".into(),
            cwd: "/repo".into(),
            title: id.into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status: AgentStatus::Idle,
            parent_agent_id: parent.map(ToOwned::to_owned),
            parent_host_id: parent_host.map(ToOwned::to_owned),
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels,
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
        };

        let mut router_labels = HashMap::new();
        router_labels.insert("orbit.role".into(), "personal_router".into());
        store
            .upsert_agent(&mk_ag("ag_router", None, None, router_labels), None)
            .expect("router");
        store
            .upsert_agent(
                &mk_ag("ag_routed_local", Some("ag_router"), None, HashMap::new()),
                None,
            )
            .expect("routed local");
        store
            .upsert_agent(
                &mk_ag(
                    "ag_remote_sub",
                    Some("ag_conv_on_host_a"),
                    Some("host_a"),
                    HashMap::new(),
                ),
                None,
            )
            .expect("remote sub");

        {
            let conn = store.conn.lock().expect("lock");
            super::backfill_legacy_session_tiers(&conn).expect("backfill");
        }

        let routed = store
            .get_agent("ag_routed_local")
            .expect("get")
            .expect("some");
        assert!(routed.is_primary_conversation());
        assert_eq!(routed.parent_agent_id, None);
        assert_eq!(routed.routed_by_agent_id(), Some("ag_router"));

        let remote_sub = store
            .get_agent("ag_remote_sub")
            .expect("get")
            .expect("some");
        assert!(remote_sub.is_subagent());
    }

    #[test]
    fn host_client_ui_prefs_lww_merge_and_reorder_pinned_agents_round_trip() {
        let store = OrbitStore::open_in_memory().expect("in-memory store");
        let now = Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "WS".into(),
                cwd: "/repo".into(),
                git_branch: None,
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
            .expect("ws_1");

        let mut prefs_a = orbit_protocol::ClientUiPrefsState::default();
        prefs_a.apply_patch(
            orbit_protocol::ClientUiPreferencesPatch {
                sidebar_sort_mode: Some(orbit_protocol::SidebarSortMode::Alphabetical),
                collapsed_project_ids: Some(std::collections::BTreeMap::from([(
                    "proj_1".to_string(),
                    true,
                )])),
                active_turn_send_behavior: Some(orbit_protocol::ActiveTurnSendBehavior::Steer),
                ..Default::default()
            },
            1000,
            false,
        );

        let (state1, changed1) = store
            .merge_host_client_ui_prefs(&prefs_a)
            .expect("first merge");
        assert!(changed1);
        let ui1 = state1.client_ui_prefs.expect("prefs persisted").to_view(1);
        assert_eq!(
            ui1.sidebar_sort_mode,
            orbit_protocol::SidebarSortMode::Alphabetical
        );
        assert_eq!(ui1.collapsed_project_ids, vec!["proj_1".to_string()]);
        assert_eq!(
            ui1.active_turn_send_behavior,
            orbit_protocol::ActiveTurnSendBehavior::Steer
        );

        // Concurrent newer edit on another field merges without clobbering older field
        let mut prefs_b = orbit_protocol::ClientUiPrefsState::default();
        prefs_b.apply_patch(
            orbit_protocol::ClientUiPreferencesPatch {
                sidebar_filter_mode: Some(orbit_protocol::SidebarFilterMode::ActiveUnread),
                collapsed_workspace_ids: Some(std::collections::BTreeMap::from([(
                    "ws_1".to_string(),
                    true,
                )])),
                ..Default::default()
            },
            2000,
            false,
        );
        let (state2, changed2) = store
            .merge_host_client_ui_prefs(&prefs_b)
            .expect("second merge");
        assert!(changed2);
        let ui2 = state2.client_ui_prefs.expect("merged prefs").to_view(2);
        assert_eq!(
            ui2.sidebar_sort_mode,
            orbit_protocol::SidebarSortMode::Alphabetical
        );
        assert_eq!(
            ui2.sidebar_filter_mode,
            orbit_protocol::SidebarFilterMode::ActiveUnread
        );
        assert_eq!(ui2.collapsed_project_ids, vec!["proj_1".to_string()]);
        assert_eq!(ui2.collapsed_workspace_ids, vec!["ws_1".to_string()]);

        // Re-merging identical snapshot is a no-op
        let (_, changed3) = store
            .merge_host_client_ui_prefs(&prefs_b)
            .expect("idempotent merge");
        assert!(!changed3);

        // Verify get_host_sync_state surfaces client_ui_prefs
        let fetched = store.get_host_sync_state().expect("get host sync state");
        assert!(fetched.client_ui_prefs.is_some());

        // Verify reorder_pinned_agents updates pinned_order across agents
        let mk_pinned = |id: &str, order: i64| AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_1".into(),
            provider: ProviderKind::ClaudeCode,
            title: id.into(),
            cwd: "/repo".into(),
            status: AgentStatus::Idle,
            mode: SessionMode::Default,
            model: None,
            effort: None,
            fast_mode: false,
            latest_seq: 1,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            parent_agent_id: None,
            parent_host_id: None,
            background: false,
            archived_at: None,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: true,
            pinned_order: order,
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
        };
        store
            .upsert_agent(&mk_pinned("ag_1", 10), None)
            .expect("ag_1");
        store
            .upsert_agent(&mk_pinned("ag_2", 20), None)
            .expect("ag_2");

        let reordered = store
            .reorder_pinned_agents(&["ag_2".to_string(), "ag_1".to_string()], 5000)
            .expect("reorder pinned");
        assert_eq!(reordered.len(), 2);
        let a2 = store.get_agent("ag_2").expect("g").expect("s");
        let a1 = store.get_agent("ag_1").expect("g").expect("s");
        assert!(a2.is_pinned && a1.is_pinned);
        assert!(
            a2.pinned_order > a1.pinned_order,
            "first pinned key must receive higher pinned_order so DESC sort places it first"
        );
    }

    #[test]
    fn recent_workspace_file_editors_fences_edits_after_conflict_resolved() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let since = Utc::now() - chrono::Duration::minutes(30);
        store
            .upsert_workspace(&sample_ws("ws_fence", "Fence Test", "/repo"))
            .expect("upsert workspace");

        // Peer 1 and Peer 2 edit src/app.rs -> Peer 2 sees Peer 1 as a recent editor.
        store
            .append_workspace_event(
                "ws_fence",
                Some("ag_1"),
                Some("alpha"),
                WorkspaceEventKind::FileEdited,
                "Edited src/app.rs",
                Some("src/app.rs"),
            )
            .expect("edit 1");
        store
            .append_workspace_event(
                "ws_fence",
                Some("ag_2"),
                Some("beta"),
                WorkspaceEventKind::FileEdited,
                "Edited src/app.rs",
                Some("src/app.rs"),
            )
            .expect("edit 2");
        let before_resolve = store
            .recent_workspace_file_editors("ws_fence", "src/app.rs", "ag_2", since)
            .expect("editors before resolve");
        assert_eq!(before_resolve.len(), 1);
        assert_eq!(before_resolve[0].0, "ag_1");

        // Resolve conflict on src/app.rs -> prior edits are fenced off so a single follow-up edit
        // by ag_2 does NOT falsely re-trigger against pre-resolution edits by ag_1.
        store
            .append_workspace_event(
                "ws_fence",
                Some("ag_2"),
                Some("beta"),
                WorkspaceEventKind::ConflictResolved,
                "Resolved src/app.rs",
                Some("src/app.rs"),
            )
            .expect("resolve");
        let after_resolve = store
            .recent_workspace_file_editors("ws_fence", "src/app.rs", "ag_2", since)
            .expect("editors after resolve");
        assert!(
            after_resolve.is_empty(),
            "edits at or before ConflictResolved must be fenced off"
        );

        // A NEW edit by ag_1 after resolution IS visible again to ag_2.
        store
            .append_workspace_event(
                "ws_fence",
                Some("ag_1"),
                Some("alpha"),
                WorkspaceEventKind::FileEdited,
                "Edited src/app.rs again",
                Some("src/app.rs"),
            )
            .expect("edit 3");
        let after_new_edit = store
            .recent_workspace_file_editors("ws_fence", "src/app.rs", "ag_2", since)
            .expect("editors after new edit");
        assert_eq!(after_new_edit.len(), 1);
        assert_eq!(after_new_edit[0].0, "ag_1");
    }

    #[test]
    fn delete_host_project_records_tombstone_blocks_stale_seed_and_allows_newer_readd() {
        let store = OrbitStore::open_in_memory().expect("open");
        let created_ts = 1_796_000_100_000i64;
        let state_after_add = store
            .upsert_host_project(&HostProjectEntry {
                project_id: "h1::/repo/deleted".into(),
                name: "deleted-repo".into(),
                directories: vec!["/repo/deleted".into()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: created_ts,
            })
            .expect("upsert");
        assert_eq!(state_after_add.projects.len(), 1);
        assert_eq!(state_after_add.updated_at_ms, created_ts);

        store
            .set_host_project_order(&["h1::/repo/deleted".into(), "h1::/repo/keep".into()], None)
            .expect("set order");

        // Deleting the last project on a host must advance updated_at_ms, record a tombstone,
        // and prune the deleted ID from project_order.
        let after_delete = store
            .delete_host_project("h1::/repo/deleted")
            .expect("delete");
        assert!(after_delete.projects.is_empty());
        let del_ts = *after_delete
            .deleted_projects
            .get("h1::/repo/deleted")
            .expect("deletion tombstone must be persisted");
        assert!(
            del_ts > created_ts,
            "tombstone timestamp ({del_ts}) must strictly exceed pre-delete project timestamp ({created_ts})"
        );
        assert!(
            after_delete.updated_at_ms >= del_ts,
            "HostSyncState.updated_at_ms must never drop backward or reset to 0 after deleting last project"
        );
        assert_eq!(after_delete.project_order, vec!["h1::/repo/keep"]);

        // A stale reconnecting client trying to re-seed the pre-deletion project must be rejected.
        let after_stale_seed = store
            .upsert_host_project(&HostProjectEntry {
                project_id: "h1::/repo/deleted".into(),
                name: "deleted-repo".into(),
                directories: vec!["/repo/deleted".into()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: created_ts,
            })
            .expect("stale seed");
        assert!(
            after_stale_seed.projects.is_empty(),
            "stale pre-deletion UpsertHostProject must not resurrect a tombstoned project"
        );
        assert_eq!(
            after_stale_seed.deleted_projects.get("h1::/repo/deleted"),
            Some(&del_ts)
        );

        // An explicit re-add at a strictly newer timestamp clears the tombstone and restores the project.
        let readd_ts = del_ts + 100;
        let after_readd = store
            .upsert_host_project(&HostProjectEntry {
                project_id: "h1::/repo/deleted".into(),
                name: "readded-repo".into(),
                directories: vec!["/repo/deleted".into()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: readd_ts,
            })
            .expect("readd");
        assert_eq!(after_readd.projects.len(), 1);
        assert_eq!(after_readd.projects[0].name, "readded-repo");
        assert!(
            !after_readd
                .deleted_projects
                .contains_key("h1::/repo/deleted"),
            "newer explicit upsert must clear prior deletion tombstone"
        );
    }
}
